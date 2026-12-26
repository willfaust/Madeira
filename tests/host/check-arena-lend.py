#!/usr/bin/env python3
"""arena-lend: a full short address map gets the unused top of the emulator's arena.

Compiles ios_arena_lend itself (cut out of virtual_ios.c) against a fake address map with the numbers of player logs:
the request fails before, and has room after. Then the cases where nothing may be given."""
import re, subprocess, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[2]
v = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
fn = v[v.index('ULONG_PTR ios_arena_lent_lo = 0;'):v.index('/* Undo of ios_sc_pa_hold_arena when the arena could not')]
short = v[v.index('/* short-map-fex-arena-pure-begin */'):v.index('/* short-map-fex-arena-pure-end */')]
C = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uintptr_t ULONG_PTR;
#define IOS_FEX_ARENA_MIN 0x40000000ull
#define IOS_FEX_ARENA_MIN_SHORT 0x20000000ull
struct reserved_area { void *base; size_t size; int fex_only; };
struct file_view { void *base; size_t size; };
static struct reserved_area reserved_areas[2]; static struct file_view views[8]; static int nviews;
#define LIST_FOR_EACH_ENTRY(c, l, t, f) for ((c) = reserved_areas; (c) < reserved_areas + 2; (c)++)
#define WINE_RB_FOR_EACH_ENTRY(c, l, t, f) for ((c) = views; (c) < views + nviews; (c)++)
static ULONG_PTR ios_fex_arena_base_unix, ios_fex_arena_end_unix, hold;
static int ios_sc_layout_mode = -1, ios_sc2_arena_top_live;
static ULONG_PTR ios_fex_arena_tail_hold(void) { return hold; }
static ULONG_PTR freed_lo, freed_hi;
static void remove_reserved_area(void *a, size_t n) {
    struct reserved_area *r = &reserved_areas[1];
    assert(!((uintptr_t)a & 0x3fff) && (uintptr_t)a + n == (uintptr_t)r->base + r->size);
    for (int i = 0; i < nviews; i++) assert((uintptr_t)views[i].base + views[i].size <= (uintptr_t)a || (uintptr_t)views[i].base >= ios_fex_arena_end_unix);
    r->size -= n; freed_lo = (uintptr_t)a; if (!freed_hi) freed_hi = (uintptr_t)a + n;
}
%s
%s
#define MB (1ull << 20)
static void map(uintptr_t base, uintptr_t end, size_t used) {
    memset(reserved_areas, 0, sizeof(reserved_areas));
    reserved_areas[0] = (struct reserved_area){ (void *)0x10000, 0x10000, 0 };
    reserved_areas[1] = (struct reserved_area){ (void *)base, end - base, 1 };
    ios_fex_arena_base_unix = base; ios_fex_arena_end_unix = end; ios_arena_lent_lo = freed_lo = freed_hi = 0;
    nviews = 0; views[nviews++] = (struct file_view){ (void *)0x20000, 0x10000 };
    if (used) views[nviews++] = (struct file_view){ (void *)base, used };
    views[nviews++] = (struct file_view){ (void *)(end + 0x10000), 0x10000 };   /* a game view above the arena */
}
static size_t room(void) { return freed_hi - freed_lo; }
int main(int c, char **a) {
    const void *lo = (void *)0x100010000, *hi = (void *)0x7180000000;
    const uintptr_t B = 0x7037660000, E = 0x70f7660000;
    int on = !(getenv("MADEIRA_ARENA_LEND") && getenv("MADEIRA_ARENA_LEND")[0] == '0');
    unsigned long long t, w; int i;
    /* The Forest, 0.3.3: 3 GB arena, 1194 MB unused at its top, 6.3 MB wanted, no gap over 3 MB */
    map(B, E, 1878 * MB); assert(room() < 0x658000);
    assert(ios_arena_lend(lo, hi, 0x658000) == on);
    if (!on) { assert(!room() && !ios_arena_lent_lo); return puts("off: nothing given"), 0; }
    assert(room() >= 0x658000 && ios_arena_lent_lo == freed_lo && reserved_areas[1].size >= 1878 * MB + 192 * MB);
    /* it can be asked again, and stops with 192 MB left for the emulator */
    for (i = 0; ios_arena_lend(lo, hi, 0x810000); i++) assert(i < 40);
    assert(reserved_areas[1].size >= 1878 * MB + 188 * MB && reserved_areas[1].size <= 1878 * MB + 210 * MB);
    /* Hollow Knight, 0.3.6: 2680 MB unused, blocks of 511 MB */
    map(B, E, 392 * MB); for (i = 0; ios_arena_lend(lo, hi, 0x20010000); i++) assert(i < 40);
    assert(room() / 0x20010000 >= 3 && reserved_areas[1].size >= 392 * MB + 508 * MB);
    /* 1 GB (Slay the Spire) fits; more is a probe and takes nothing (Fallout 4, Quaver) */
    map(B, E, 120 * MB); assert(ios_arena_lend(lo, hi, 0x40010000) && room() >= 0x40010000);
    map(B, E, 120 * MB); assert(!ios_arena_lend(lo, hi, 0x80010000) && !ios_arena_lend(lo, hi, 0x3887448000) && !room());
    /* 17 GB map: a 2 GB arena */
    map(0x3c0000000, 0x440000000, 400 * MB); assert(ios_arena_lend(lo, (void *)0x458000000, 0x20010000) && room() >= 0x20010000);
    /* never: Memory+ (512 GB map), a request that may not go there, a Chromium layout, a tail kept for a 32-bit program, a full arena */
    map(0x7c00000000, 0x8000000000, 400 * MB); assert(!ios_arena_lend(lo, (void *)0x8000000000, 0x810000));
    map(B, E, 392 * MB); assert(!ios_arena_lend((void *)0x100010000, (void *)0x200000000, 0x810000));
    ios_sc_layout_mode = 2; assert(!ios_arena_lend(lo, hi, 0x810000)); ios_sc_layout_mode = 0;
    hold = 3072 * MB; assert(!ios_arena_lend(lo, hi, 0x810000)); hold = 0;
    map(B, E, 3000 * MB); assert(!ios_arena_lend(lo, hi, 0x810000) && !room());
    for (t = 0; t < 4096 * MB; t += 4 * MB) for (w = 0x10000; w < 0x60000000; w = w * 3 / 2) {
        unsigned long long g = ios_arena_lend_size(t, w);
        assert(!(g & 0x3fffff) && (!g || (g >= w + 0x20000 && t - g >= (w > 64 * MB ? 512 : 192) * MB)));
    }
    return puts("on: all cases"), 0;
}
''' % (short, fn)
with tempfile.TemporaryDirectory() as d:
    src = Path(d) / 't.c'; src.write_text(C)
    subprocess.run(['cc', '-std=gnu11', '-Wall', '-Wno-unused-function', '-Werror', '-o', d + '/t', str(src)], check=True)
    for env in ({}, {'MADEIRA_ARENA_LEND': '0'}):
        print(subprocess.run([d + '/t'], env=env, check=True, capture_output=True, text=True).stdout.strip())
# both places that end a request with STATUS_NO_MEMORY ask, and never for the emulator itself
body = v[v.index('            if (!ceiling_relaxable && !stack_spill_late)\n'):]
body = body[:body.index('return STATUS_NO_MEMORY;')]
assert re.search(r'!fex_arena_covers\([^;]*ios_arena_lend\( start, end, view_size \)[^;]*map_free_area', body, re.S), 'limited request'
loop = v[v.index("MAP_FAILED &&\n                view_size > host_size && ios_exact_fit_on()"):]
loop = loop[:loop.index('ios_af_set( 3')]
assert re.search(r'errno == ENOMEM && !fex_arena_covers\([^;]*ios_arena_lend\([^;]*continue;', loop, re.S), 'unlimited request'
sig = (root / 'build/ntdll-unix/signal_arm64_ios.c').read_text()
assert 'if (lent && a >= lent && a < ios_fex_arena_end_unix) return 0;' in sig, 'page repair must skip guest memory'
fex = (root / 'FEX/Source/Windows/Common/InvalidationTracker.cpp').read_text()
num = re.search(r'ProcessWineIosArenaLent = (\d+)', (root / 'wine/include/winternl.h').read_text()).group(1)
assert f'ProcessWineIosArenaLent = {num};' in fex and '!IsLentRange(Address, Size)' in fex, 'code in the lent part must be tracked'
assert 'case ProcessWineIosArenaLent:' in (root / 'build/ntdll-unix/process_ios.c').read_text()
print('PASS')
