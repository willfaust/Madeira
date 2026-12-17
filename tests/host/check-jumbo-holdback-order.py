#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify jumbo holdback hardening, init order, and ml997/rdr65 63 GB arena safety.

On a 512 GB non-extended-VA iPad (e.g. iPad13,4), startup has a 48 GB free hole
at [0x73ffff0000, 0x8000000000) and a ~7.2 GB free hole at
[0x7038000000, 0x71ffe00000). UE5 FMallocBinned3 issues an unhinted 48 GB
(0xc00000000 / 49152 MB) MEM_RESERVE | MEM_TOP_DOWN.

Checks:
  1. Textually in build/ntdll-unix/loader_ios.c: ios_jumbo_holdback_init() runs
     after init_thread_stack(), before ios_reserve_fex_arena(), and both run
     before load_ntdll().
  2. Behaviorally against build/ntdll-unix/virtual_ios.c's real
     ios_jumbo_holdback_init(), ios_jumbo_holdback_take(), and
     ios_reserve_fex_arena() compiled with -Wall -Wextra -Werror and ASan/UBSan:
     - default (jumbo-mb = 0): no-op, FEX takes its 16 GB high band;
     - negative jumbo-mb (-1, -49152): rejected before unsigned conversion,
       no holdback, FEX keeps its 16 GB high band;
     - 512 GB iPad + jumbo-mb = 49152 before FEX arena: holds
       [0x7400000000, 0x8000000000), FEX reserves 4 GB in the 7.2 GB hole via
       ml801, and ios_jumbo_holdback_take(48 GB) serves the reserve once;
     - if FEX took [0x7c00000000, 0x8000000000) first: jumbo-mb = 49152 fails to
       hold, demonstrating why holdback init must precede arena reservation;
     - exact-fit unaligned hole bounds: never underflows below hole_start into an
       occupied region; succeeds only when a 64 KB-aligned sub-range fits strictly
       inside [hole_start, hole_end);
     - ml997/rdr65 63 GB map (4162 MB, 4992 MB, 9946 MB holes + jumbo-mb = 9216):
       holds 9216 MB in the 9946 MB hole and FEX still gets a 4 GB arena;
     - starved single-hole 63 GB map (only one >= 2 GB hole above 8 GB +
       jumbo-mb = 9216): holdback declines so FEX still gets its arena instead of
       hitting "ml774 NO ARENA RESERVED";
     - single 12 GB hole on 63 GB map with jumbo-mb = 9216: leaves >= 2 GB
       headroom in the same hole, so both holdback and 2 GB FEX arena succeed.
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
loader = (root / "build/ntdll-unix/loader_ios.c").read_text()
virtual = (root / "build/ntdll-unix/virtual_ios.c").read_text()

# --- 1. Wiring check in loader_ios.c -----------------------------------------
fn_start = loader.index("void start_main_thread(")
fn_body = loader[fn_start:loader.index("\n}\n", fn_start) + 3]

pos_stack = fn_body.index("init_thread_stack(")
pos_jumbo = fn_body.index("ios_jumbo_holdback_init();")
pos_arena = fn_body.index("ios_reserve_fex_arena();")
pos_ntdll = fn_body.index("load_ntdll();")

assert pos_stack < pos_jumbo < pos_arena < pos_ntdll, (
    f"unexpected init order in start_main_thread: "
    f"stack={pos_stack}, jumbo={pos_jumbo}, arena={pos_arena}, ntdll={pos_ntdll}"
)
print("PASS: loader_ios.c calls ios_jumbo_holdback_init() before ios_reserve_fex_arena() and load_ntdll()")

# --- 2. Extract real C logic from virtual_ios.c ------------------------------
jumbo_start = virtual.index("static uintptr_t ios_jumbo_hold_base;")
jumbo_end_marker = virtual.index("static uintptr_t ios_jumbo_holdback_take( size_t size )\n{", jumbo_start)
jumbo_src = virtual[jumbo_start:virtual.index("\n}\n", jumbo_end_marker) + 3]

arena_start = virtual.index("void ios_reserve_fex_arena(void)\n{")
arena_src = virtual[arena_start:virtual.index("\n}\n", arena_start) + 3]

harness = r'''
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <stdarg.h>
#include <errno.h>
#include <sys/mman.h>

typedef int kern_return_t;
typedef unsigned int mach_msg_type_number_t, natural_t;
typedef int vm_prot_t, vm_inherit_t;
typedef uint64_t mach_vm_address_t, mach_vm_size_t;
typedef int *vm_region_recurse_info_t, *task_info_t;
typedef struct { int protection; } vm_region_submap_info_data_64_t;
typedef struct { unsigned long long max_address; } task_vm_info_data_t;
typedef uintptr_t ULONG_PTR;
typedef size_t SIZE_T;
typedef unsigned int ULONG, NTSTATUS;
typedef void *HANDLE;
typedef struct { void *LowestStartingAddress; void *HighestEndingAddress; SIZE_T Alignment; } MEM_ADDRESS_REQUIREMENTS;
typedef struct { unsigned long long Type; void *Pointer; } MEM_EXTENDED_PARAMETER;

#define KERN_SUCCESS 0
#define KERN_NO_SPACE 3
#define KERN_FAILURE 5
#define VM_REGION_SUBMAP_INFO_COUNT_64 1
#define TASK_VM_INFO 22
#define TASK_VM_INFO_COUNT 1
#define VM_FLAGS_FIXED 0
#define VM_FLAGS_ANYWHERE 1
#define MEMORY_OBJECT_NULL 0
#define VM_PROT_ALL 7
#define VM_INHERIT_COPY 1
#define MEM_RESERVE 0x2000
#define MEM_RESERVE_PLACEHOLDER 0x40000000
#define PAGE_NOACCESS 1
#define MemExtendedParameterAddressRequirements 1
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))

static int mach_task_self(void) { return 1; }
static HANDLE NtCurrentProcess(void) { return (HANDLE)(uintptr_t)1; }
static NTSTATUS NtAllocateVirtualMemoryEx(HANDLE p, void **b, SIZE_T *s, ULONG t, ULONG pr,
                                          MEM_EXTENDED_PARAMETER *ep, ULONG c)
{
    (void)p; (void)b; (void)s; (void)t; (void)pr; (void)ep; (void)c;
    return 0xc0000017u;
}

struct reg { uint64_t lo, hi; };
static struct reg map[64];
static int map_n;
static uint64_t fake_ceiling = 0x8000000000ull;
static int tryfixed_calls;

static void map_add(uint64_t lo, uint64_t hi)
{
    int i = map_n++;
    while (i > 0 && map[i - 1].lo > lo) { map[i] = map[i - 1]; i--; }
    map[i].lo = lo; map[i].hi = hi;
}

static int map_overlaps(uint64_t lo, uint64_t hi)
{
    for (int i = 0; i < map_n; i++)
        if (map[i].lo < hi && lo < map[i].hi) return 1;
    return 0;
}

static void map_remove(uint64_t lo, uint64_t hi)
{
    struct reg keep[64];
    int n = 0;
    for (int i = 0; i < map_n; i++)
    {
        if (map[i].hi <= lo || map[i].lo >= hi) { keep[n++] = map[i]; continue; }
        if (map[i].lo < lo) { keep[n].lo = map[i].lo; keep[n].hi = lo; n++; }
        if (map[i].hi > hi) { keep[n].lo = hi; keep[n].hi = map[i].hi; n++; }
    }
    memcpy(map, keep, sizeof(keep[0]) * (size_t)n);
    map_n = n;
}

static kern_return_t mach_vm_region_recurse(int t, mach_vm_address_t *a, mach_vm_size_t *s, natural_t *d,
                                            vm_region_recurse_info_t i, mach_msg_type_number_t *c)
{
    (void)t; (void)d; (void)i; (void)c;
    for (int k = 0; k < map_n; k++)
        if (map[k].hi > *a)
        {
            *a = map[k].lo;
            *s = map[k].hi - map[k].lo;
            return KERN_SUCCESS;
        }
    return 1;
}

static kern_return_t task_info(int t, int f, task_info_t out, mach_msg_type_number_t *c)
{
    (void)t; (void)f; (void)c;
    ((task_vm_info_data_t *)out)->max_address = fake_ceiling;
    return KERN_SUCCESS;
}

static kern_return_t mach_vm_map(int t, mach_vm_address_t *a, mach_vm_size_t s, mach_vm_size_t mask, int flags,
                                 int obj, uint64_t off, int copy, vm_prot_t cur, vm_prot_t max, vm_inherit_t inh)
{
    uint64_t align = mask ? mask : 0;
    (void)t; (void)obj; (void)off; (void)copy; (void)cur; (void)max; (void)inh;
    if (flags == VM_FLAGS_FIXED)
    {
        if (*a + s > fake_ceiling || map_overlaps(*a, *a + s)) return KERN_NO_SPACE;
        map_add(*a, *a + s);
        return KERN_SUCCESS;
    }
    /* VM_FLAGS_ANYWHERE: scan upward from *a for the first aligned free hole below fake_ceiling */
    {
        uint64_t cursor = (*a + align) & ~align;
        for (int i = 0; i < map_n; i++)
        {
            if (map[i].hi <= cursor) continue;
            if (map[i].lo > cursor && map[i].lo - cursor >= s && cursor + s <= fake_ceiling)
            {
                map_add(cursor, cursor + s);
                *a = cursor;
                return KERN_SUCCESS;
            }
            if (map[i].hi > cursor) cursor = (map[i].hi + align) & ~align;
        }
        if (cursor <= fake_ceiling && fake_ceiling - cursor >= s)
        {
            map_add(cursor, cursor + s);
            *a = cursor;
            return KERN_SUCCESS;
        }
    }
    return KERN_NO_SPACE;
}

static kern_return_t mach_vm_deallocate(int t, mach_vm_address_t a, mach_vm_size_t s)
{
    (void)t;
    map_remove(a, a + s);
    return KERN_SUCCESS;
}

static void *anon_mmap_tryfixed(void *start, size_t size, int prot, int flags)
{
    uint64_t lo = (uint64_t)(uintptr_t)start, hi = lo + size;
    (void)prot; (void)flags;
    tryfixed_calls++;
    if (hi > fake_ceiling || map_overlaps(lo, hi)) { errno = ENOMEM; return MAP_FAILED; }
    map_add(lo, hi);
    return start;
}

static int fake_munmap(void *a, size_t s)
{
    map_remove((uint64_t)(uintptr_t)a, (uint64_t)(uintptr_t)a + s);
    return 0;
}
#define munmap fake_munmap

static long long cfg_jumbo_mb;
static long long cfg_jumbo_keep_mb;
static long long cfg_arena_mb;
static long long madeira_cfg_int(const char *key, long long def)
{
    if (!strcmp(key, "jumbo-mb")) return cfg_jumbo_mb;
    if (!strcmp(key, "jumbo-keep-mb")) return cfg_jumbo_keep_mb;
    if (!strcmp(key, "arena-mb")) return cfg_arena_mb;
    return def;
}

static unsigned long long ios_layerkit_lo, ios_layerkit_hi;
static int ios_sc_brp_layout;
static ULONG_PTR ios_fex_arena_base_unix, ios_fex_arena_end_unix;
static int ios_sc_pa_hold_arena(mach_vm_address_t *a, SIZE_T *s) { (void)a; (void)s; return 0; }
static void ios_sc_pa_drop_hold(void) {}
static int mmap_add_fex_reserved_area(void *base, SIZE_T size) { (void)base; (void)size; return 1; }

static char logbuf[1 << 16];
static size_t loglen;
static int capture_dprintf(int fd, const char *fmt, ...)
{
    va_list ap;
    int w;
    (void)fd;
    va_start(ap, fmt);
    w = vsnprintf(logbuf + loglen, sizeof(logbuf) - loglen, fmt, ap);
    va_end(ap);
    if (w > 0)
    {
        size_t avail = sizeof(logbuf) - 1 - loglen;
        loglen += ((size_t)w < avail) ? (size_t)w : avail;
    }
    return w;
}
#define dprintf capture_dprintf
#define ERR(...) capture_dprintf(2, __VA_ARGS__)
''' + jumbo_src + '\n' + arena_src + r'''
#undef ERR
#undef dprintf
#undef munmap

#define MB(x) ((uint64_t)(x) << 20)
#define GB(x) ((uint64_t)(x) << 30)

static void setup_ipad_512gb_map(void)
{
    fake_ceiling = 0x8000000000ull;
    map_n = 0;
    /* Occupied low VA up to 0x7038000000, leaving ~7.2 GB free at [0x7038000000, 0x71ffe00000),
     * then occupied [0x71ffe00000, 0x73ffff0000), leaving 48 GB + 64 KB at [0x73ffff0000, 0x8000000000). */
    map_add(0x0000000000ull, 0x7038000000ull);
    map_add(0x71ffe00000ull, 0x73ffff0000ull);
}

static void setup_rdr65_63gb_map(uint64_t *h3_lo, uint64_t *h3_hi)
{
    /* 63 GB free-ID map with rdr63/rdr65's three free holes: 4162 MB, 4992 MB, 9946 MB. */
    uint64_t c = 0x0fc0000000ull; /* 63 GB */
    uint64_t a_lo = GB(10), a_hi = a_lo + MB(4162);
    uint64_t b_lo = GB(20), b_hi = b_lo + MB(4992);
    uint64_t c_lo = GB(36), c_hi = c_lo + MB(9946);
    fake_ceiling = c;
    map_n = 0;
    map_add(0, a_lo);
    map_add(a_hi, b_lo);
    map_add(b_hi, c_lo);
    map_add(c_hi, c);
    *h3_lo = c_lo;
    *h3_hi = c_hi;
}

int main(int argc, char **argv)
{
    const char *mode = argc > 1 ? argv[1] : "";
    const uint64_t gb48 = MB(49152);

    unsetenv("MADEIRA_FEX_ARENA");
    unsetenv("WINE_IOS_FEX_ARENA_BASE");
    unsetenv("WINE_IOS_FEX_ARENA_SIZE");

    if (!strcmp(mode, "default-off"))
    {
        setup_ipad_512gb_map();
        cfg_jumbo_mb = 0;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_base != 0 || ios_jumbo_hold_size != 0 || tryfixed_calls != 0)
        {
            fprintf(stderr, "FAIL: jumbo-mb=0 created a holdback\n");
            return 1;
        }
        ios_reserve_fex_arena();
        if (ios_fex_arena_base_unix != 0x7c00000000ull ||
            ios_fex_arena_end_unix - ios_fex_arena_base_unix != GB(16))
        {
            fprintf(stderr, "FAIL: default FEX arena expected 16 GB at 0x7c00000000, got 0x%llx..0x%llx\n",
                    (unsigned long long)ios_fex_arena_base_unix,
                    (unsigned long long)ios_fex_arena_end_unix);
            return 1;
        }
        printf("PASS: jumbo-mb=0 is a no-op and FEX keeps its 16 GB high band\n");
        return 0;
    }

    if (!strcmp(mode, "negative-jumbo-mb") || !strcmp(mode, "negative-jumbo-mb-large"))
    {
        setup_ipad_512gb_map();
        cfg_jumbo_mb = !strcmp(mode, "negative-jumbo-mb") ? -1 : -49152;
        cfg_jumbo_keep_mb = -128;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_base != 0 || ios_jumbo_hold_size != 0 ||
            ios_jumbo_hold_keep != 0 || tryfixed_calls != 0)
        {
            fprintf(stderr, "FAIL: negative jumbo-mb=%lld was not rejected\n", cfg_jumbo_mb);
            return 1;
        }
        ios_reserve_fex_arena();
        if (ios_fex_arena_base_unix != 0x7c00000000ull ||
            ios_fex_arena_end_unix - ios_fex_arena_base_unix != GB(16))
        {
            fprintf(stderr, "FAIL: FEX arena broken after negative jumbo-mb\n");
            return 1;
        }
        printf("PASS: negative jumbo-mb=%lld rejected cleanly without wraparound\n", cfg_jumbo_mb);
        return 0;
    }

    if (!strcmp(mode, "ue5-48g"))
    {
        setup_ipad_512gb_map();
        cfg_jumbo_mb = 49152;
        cfg_jumbo_keep_mb = -64; /* negative keep floor must stay 0 */
        cfg_arena_mb = 4096;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_base != 0x7400000000ull || ios_jumbo_hold_size != gb48 || ios_jumbo_hold_keep != 0)
        {
            fprintf(stderr, "FAIL: expected hold [0x7400000000, +49152 MB), got 0x%llx +%llu MB\n",
                    (unsigned long long)ios_jumbo_hold_base, (unsigned long long)(ios_jumbo_hold_size >> 20));
            return 1;
        }
        /* FEX arena runs next and gets 4 GB in the 7.2 GB hole via ml801. */
        ios_reserve_fex_arena();
        if (ios_fex_arena_base_unix < 0x7038000000ull || ios_fex_arena_end_unix > 0x71ffe00000ull ||
            ios_fex_arena_end_unix - ios_fex_arena_base_unix != GB(4))
        {
            fprintf(stderr, "FAIL: expected 4 GB FEX arena in 7.2 GB hole, got 0x%llx..0x%llx\n",
                    (unsigned long long)ios_fex_arena_base_unix,
                    (unsigned long long)ios_fex_arena_end_unix);
            return 1;
        }
        if (ios_jumbo_holdback_take(gb48) != 0x7400000000ull)
        {
            fprintf(stderr, "FAIL: 48 GB UE5 reserve did not receive the holdback\n");
            return 1;
        }
        if (map_overlaps(0x7400000000ull, 0x8000000000ull) || ios_jumbo_hold_size != 0)
        {
            fprintf(stderr, "FAIL: holdback was not unmapped/cleared after take\n");
            return 1;
        }
        if (ios_jumbo_holdback_take(gb48) != 0)
        {
            fprintf(stderr, "FAIL: holdback was handed out twice\n");
            return 1;
        }
        printf("PASS: 512 GB iPad jumbo-mb=49152 holds [0x7400000000, 0x8000000000), FEX gets 4 GB in 7.2 GB hole, UE5 takes 48 GB once\n");
        return 0;
    }

    if (!strcmp(mode, "fex-first-breaks-48g"))
    {
        setup_ipad_512gb_map();
        /* Old order: FEX reserves 16 GB at [0x7c00000000, 0x8000000000) first. */
        ios_reserve_fex_arena();
        cfg_jumbo_mb = 49152;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_base != 0 || ios_jumbo_hold_size != 0)
        {
            fprintf(stderr, "FAIL: unexpectedly held 48 GB after FEX broke the hole\n");
            return 1;
        }
        printf("PASS: FEX high-band reservation before holdback breaks the 48 GB hole (confirming init order)\n");
        return 0;
    }

    if (!strcmp(mode, "unaligned-exact-fit-underflow") || !strcmp(mode, "unaligned-slack-underflow"))
    {
        /* Unaligned hole_start = 0x7400004000 (not 64 KB-aligned):
         *   - exact-fit: [0x7400004000, 0x8000004000) has raw size == 48 GB, aligned size == 48 GB - 64 KB
         *   - slack<64K: [0x7400004000, 0x800000c000) has raw size == 48 GB + 32 KB, aligned size == 48 GB - 64 KB
         * Old masking `(best_at + (best - want)) & ~0xffff` produced 0x7400000000 < hole_start! */
        uint64_t hole_start = 0x7400004000ull;
        uint64_t hole_end = !strcmp(mode, "unaligned-exact-fit-underflow")
                            ? (hole_start + gb48)
                            : (hole_start + gb48 + 0x8000ull);
        fake_ceiling = 0x8000010000ull;
        map_n = 0;
        map_add(0x0000000000ull, 0x7038000000ull);
        map_add(0x71ffe00000ull, hole_start);
        map_add(hole_end, fake_ceiling);
        cfg_jumbo_mb = 49152;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_base != 0 || ios_jumbo_hold_size != 0 || tryfixed_calls != 0)
        {
            fprintf(stderr, "FAIL: %s underflowed or attempted reservation (base=0x%llx calls=%d)\n",
                    mode, (unsigned long long)ios_jumbo_hold_base, tryfixed_calls);
            return 1;
        }
        printf("PASS: %s rejects unaligned hole without underflowing below hole_start\n", mode);
        return 0;
    }

    if (!strcmp(mode, "unaligned-exact-fit-ok"))
    {
        /* Both ends unaligned, but 64 KB-aligned sub-range [0x7400000000, 0x8000000000) is exact 48 GB. */
        uint64_t hole_start = 0x73ffff4000ull;
        uint64_t hole_end   = 0x8000004000ull;
        fake_ceiling = 0x8000010000ull;
        map_n = 0;
        map_add(0x0000000000ull, 0x7038000000ull);
        map_add(0x71ffe00000ull, hole_start);
        map_add(hole_end, fake_ceiling);
        cfg_jumbo_mb = 49152;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_size != gb48 ||
            ios_jumbo_hold_base < hole_start ||
            ios_jumbo_hold_base + ios_jumbo_hold_size > hole_end ||
            (ios_jumbo_hold_base & 0xffffull) != 0 ||
            ios_jumbo_hold_base != 0x7400000000ull)
        {
            fprintf(stderr, "FAIL: unaligned-exact-fit-ok bad placement base=0x%llx size=0x%llx\n",
                    (unsigned long long)ios_jumbo_hold_base, (unsigned long long)ios_jumbo_hold_size);
            return 1;
        }
        ios_reserve_fex_arena();
        if (ios_fex_arena_end_unix - ios_fex_arena_base_unix != GB(4))
        {
            fprintf(stderr, "FAIL: FEX arena failed after unaligned exact-fit hold\n");
            return 1;
        }
        printf("PASS: unaligned-exact-fit-ok places 64 KB-aligned base=0x%llx strictly inside [0x%llx, 0x%llx)\n",
               (unsigned long long)ios_jumbo_hold_base,
               (unsigned long long)hole_start, (unsigned long long)hole_end);
        return 0;
    }

    if (!strcmp(mode, "rdr65-63gb"))
    {
        uint64_t h3_lo = 0, h3_hi = 0;
        setup_rdr65_63gb_map(&h3_lo, &h3_hi);
        cfg_jumbo_mb = 9216;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_size != MB(9216) ||
            ios_jumbo_hold_base < h3_lo ||
            ios_jumbo_hold_base + ios_jumbo_hold_size > h3_hi ||
            (ios_jumbo_hold_base & 0xffffull) != 0)
        {
            fprintf(stderr, "FAIL: rdr65 63 GB holdback failed or out of bounds (base=0x%llx size=%llu MB)\n",
                    (unsigned long long)ios_jumbo_hold_base, (unsigned long long)(ios_jumbo_hold_size >> 20));
            return 1;
        }
        ios_reserve_fex_arena();
        if (ios_fex_arena_end_unix - ios_fex_arena_base_unix != GB(4) ||
            strstr(logbuf, "NO ARENA RESERVED") != NULL)
        {
            fprintf(stderr, "FAIL: rdr65 63 GB FEX arena expected 4 GB, got 0x%llx..0x%llx\n%s\n",
                    (unsigned long long)ios_fex_arena_base_unix,
                    (unsigned long long)ios_fex_arena_end_unix, logbuf);
            return 1;
        }
        if (ios_jumbo_holdback_take(MB(8960)) == 0)
        {
            fprintf(stderr, "FAIL: rdr65 8960 MB reserve did not get the 9216 MB holdback\n");
            return 1;
        }
        printf("PASS: ml997/rdr65 63 GB map holds 9216 MB, leaves FEX a 4 GB arena, and serves 8960 MB\n");
        return 0;
    }

    if (!strcmp(mode, "rdr65-63gb-starved"))
    {
        /* 63 GB map with a 4 GB hole BELOW FEX's 8 GB floor (unusable by plan[]),
         * two small < 2 GB holes above 8 GB (1536 MB, 1024 MB), and only ONE
         * >= 2 GB hole above 8 GB (9946 MB). Holding 9216 MB would leave 730 MB
         * and starve FEX into "ml774 NO ARENA RESERVED". */
        uint64_t c = 0x0fc0000000ull;
        fake_ceiling = c;
        map_n = 0;
        map_add(0, GB(2));
        map_add(GB(6), GB(10));                /* [2G, 6G) = 4 GB below FEX's 8 GB floor */
        map_add(GB(10) + MB(1536), GB(20));    /* 1536 MB above 8 GB */
        map_add(GB(20) + MB(1024), GB(36));    /* 1024 MB above 8 GB */
        map_add(GB(36) + MB(9946), c);         /* 9946 MB single large hole above 8 GB */

        cfg_jumbo_mb = 9216;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_base != 0 || ios_jumbo_hold_size != 0 || tryfixed_calls != 0)
        {
            fprintf(stderr, "FAIL: starved 63 GB map held %llu MB and would starve FEX\n",
                    (unsigned long long)(ios_jumbo_hold_size >> 20));
            return 1;
        }
        ios_reserve_fex_arena();
        if (ios_fex_arena_end_unix - ios_fex_arena_base_unix < GB(2) ||
            strstr(logbuf, "NO ARENA RESERVED") != NULL)
        {
            fprintf(stderr, "FAIL: starved 63 GB map still left FEX without an arena\n%s\n", logbuf);
            return 1;
        }
        printf("PASS: starved single-hole 63 GB map declines jumbo holdback and FEX gets %llu GB arena\n",
               (unsigned long long)((ios_fex_arena_end_unix - ios_fex_arena_base_unix) >> 30));
        return 0;
    }

    if (!strcmp(mode, "rdr65-63gb-same-hole-headroom"))
    {
        /* Single 12 GB hole above 8 GB with jumbo-mb = 9216 leaves 3 GB >= 2 GB
         * at the bottom of the same hole, so both holdback and 2 GB FEX arena succeed. */
        uint64_t c = 0x0fc0000000ull;
        fake_ceiling = c;
        map_n = 0;
        map_add(0, GB(36));
        map_add(GB(36) + MB(12288), c);

        cfg_jumbo_mb = 9216;
        ios_jumbo_holdback_init();
        if (ios_jumbo_hold_size != MB(9216) || (ios_jumbo_hold_base & 0xffffull) != 0)
        {
            fprintf(stderr, "FAIL: 12 GB single hole should hold 9216 MB with 3 GB left for FEX\n");
            return 1;
        }
        ios_reserve_fex_arena();
        if (ios_fex_arena_end_unix - ios_fex_arena_base_unix != GB(2) ||
            strstr(logbuf, "NO ARENA RESERVED") != NULL)
        {
            fprintf(stderr, "FAIL: expected 2 GB FEX arena in 3 GB remainder, got 0x%llx..0x%llx\n",
                    (unsigned long long)ios_fex_arena_base_unix,
                    (unsigned long long)ios_fex_arena_end_unix);
            return 1;
        }
        printf("PASS: 12 GB single hole holds 9216 MB at top and leaves 2 GB FEX arena at bottom\n");
        return 0;
    }

    fprintf(stderr, "unknown mode %s\n", mode);
    return 2;
}
'''

cc = os.environ.get("CC", "cc")
with tempfile.TemporaryDirectory(prefix="madeira-jumbo-order-") as tmp:
    c = Path(tmp) / "h.c"
    exe = Path(tmp) / "h"
    c.write_text(harness)
    subprocess.run(
        [
            cc, "-std=gnu11", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            "-o", str(exe), str(c),
        ],
        check=True,
    )
    modes = (
        "default-off",
        "negative-jumbo-mb",
        "negative-jumbo-mb-large",
        "ue5-48g",
        "fex-first-breaks-48g",
        "unaligned-exact-fit-underflow",
        "unaligned-slack-underflow",
        "unaligned-exact-fit-ok",
        "rdr65-63gb",
        "rdr65-63gb-starved",
        "rdr65-63gb-same-hole-headroom",
    )
    for mode in modes:
        run = subprocess.run([str(exe), mode], capture_output=True, text=True)
        print(run.stdout, end="")
        assert run.returncode == 0, (mode, run.stdout + run.stderr)
