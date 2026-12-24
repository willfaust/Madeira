#!/usr/bin/env python3
"""pool-reserve-lend: compile the real pool allocator, the child-boot reserve and the image load's last retry, and
replay refusals from player logs.

Blender (0.2.215, iPhone14,6): bump 0x1e7c8000, pool 0x20000000, tail 0x1004000, four images of 0x48000 to 0x128000
bytes refused with 8.2 MB left. Off (default) must still refuse them; on must place them; a child's own boot, a request
that is too big and a session without a reserve behave as before. A host allocator check, not a device test."""
from pathlib import Path
import os, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'build/ntdll-unix/virtual_ios.c').read_text()


def function(signature):
    start = source.index(signature)
    return source[start:source.index('\n}', start) + 2] + '\n'


start = source.index('static __thread int ios_pool_child_boot;')
reserve = source[start:source.index('static int ios_pool_grace_steps(', start)]
helpers = ''.join(function(s) for s in (
    'static size_t ios_pool_hole_head_place(', 'static size_t ios_pool_holes_head_place(',
    'static int ios_pool_skip_pieces(', 'static int ios_pool_best_fit(', 'static int ios_pool_keep_big('))
grace = source[source.index('static __thread int ios_pool_under_vmutex;'):start]
grace = grace[:grace.index('\n') + 1]
steps = function('static int ios_pool_grace_steps(')
allocator = function('static size_t ios_pool_alloc_range_ex(')
at = source.index('if (offset == (size_t)-1 &&\n                    ios_pool_reserve_can_lend(')
call = source[at:source.index('\n                }\n', at) + 19]
assert source.count('ios_pool_reserve_lent = 1;') == 1 and call.index('ios_pool_reserve_lent = 1;') < call.index('ios_pool_reserve_lent = 0;')
assert source.index('ios_pool_tail_for_head( alloc_size, "image" )') < at < source.index('EXHAUSTED (image %p'), \
    'the reserve is the last resort, after every other route and before the load fails'

harness = r'''
#define _DEFAULT_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <pthread.h>
#include <unistd.h>
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "failed line %d: %s\n", __LINE__, #c); exit(1); } } while (0)
#define IOS_POOL_BIG_MIN (64u * 1024 * 1024)
#define IOS_POOL_LEDGER_MAX 1024
#define IOS_POOL_FREE_MAX 256
#define IOS_POOL_REUSE_GRACE_SEC 3
struct ios_pool_free { size_t off, size; time_t freed_at; int advised; uint64_t tag; };
struct ios_pool_alloc { size_t off, size; void *peb; uint64_t tag; };
static struct ios_pool_free ios_pool_freelist[IOS_POOL_FREE_MAX];
static struct ios_pool_alloc ios_pool_ledger[IOS_POOL_LEDGER_MAX];
static size_t ios_pool_full_lost;
static int ios_pool_free_count, ios_pool_ledger_count, ios_pool_last_alloc_reused;
static __thread int ios_pool_last_same_image;
static size_t jit_pool_offset, jit_pool_size, ios_jit_tail_reserved, ios_jit_hole_off_eff, ios_jit_hole_end_eff;
static size_t ios_jit_hole2_off, ios_jit_hole2_end, ios_pool_big_off, ios_pool_big_size;
static int ios_pool_big_taken;
static time_t ios_pool_big_freed_at;
static pthread_mutex_t ios_pool_lock = PTHREAD_MUTEX_INITIALIZER;
static void *ios_jit_rx_base_global = (void *)(uintptr_t)0x148000000ULL;
static void *ios_jit_rw_base_global = (void *)(uintptr_t)0x7929000000ULL;
static size_t ios_jit_pool_size_global, ios_jit_low_size_global;
static uintptr_t ios_wow_base(void) { return 0; }
static struct { uintptr_t user_va, user_va_end, jit_rw_alias; } ios_jit_anon_aliases[16];
static int ios_jit_anon_alias_count;
static void *ios_jit_current_peb(void) { return (void *)(uintptr_t)1; }
static void ios_mono_alias_retire(uintptr_t va) { (void)va; }
static int ios_pool_range_execable(size_t off, size_t size, unsigned *cur, unsigned *max)
{ (void)off; (void)size; if (cur) *cur = 5; if (max) *max = 7; return 1; }
static int ios_pool_live_overlap(uintptr_t start, size_t size, size_t *off_out, void **peb_out)
{ (void)start; (void)size; (void)off_out; (void)peb_out; return 0; }
typedef int (*ios_pool_region_fn)(uint64_t *, uint64_t *, unsigned *);
static int ios_pool_mach_region(uint64_t *a, uint64_t *s, unsigned *p) { (void)a; (void)s; (void)p; return -1; }
static int ios_pool_execable_runs(uint64_t rx, size_t off, size_t size, ios_pool_region_fn fn, size_t *ro, size_t *rs, int max)
{ (void)rx; (void)off; (void)size; (void)fn; (void)ro; (void)rs; (void)max; return 0; }
static const char *ios_pe_module_name(void *b, size_t s) { (void)b; (void)s; return "test.dll"; }
''' + grace + reserve + steps + helpers + allocator + r'''
#define ios_pool_alloc_range_vm(s, l, t) ios_pool_alloc_range_ex(s, l, (size_t)-1, 0, t)
static size_t load(size_t alloc_size)
{
    void *image_base = 0; size_t image_size = alloc_size; uint64_t image_tag = 0;
    size_t offset = ios_pool_alloc_range_vm(alloc_size, jit_pool_size - ios_jit_tail_reserved, image_tag);
    ''' + call + r'''
    return offset;
}
#define FAIL ((size_t)-1)
int main(int argc, char **argv)
{
    int lend = argc > 1 && argv[1][0] == '1', kept = !(argc > 2 && argv[2][0] == '0');
    size_t want[] = {0x48000, 0x128000, 0x100000, 0x38000}, i;

    jit_pool_size = ios_jit_pool_size_global = 0x20000000; ios_jit_tail_reserved = 0x1004000; jit_pool_offset = 0x1e7c8000;
    for (i = 0; i < 4; i++) CHECK((load(want[i]) != FAIL) == (lend || !kept));
    CHECK(!ios_pool_reserve_lent);
    CHECK(jit_pool_offset <= jit_pool_size - ios_jit_tail_reserved);
    /* too big for the whole gap: refused on every setting */
    CHECK(load(0x900000) == FAIL);
    /* a child's ntdll stage still reaches what is left */
    ios_pool_child_boot_set(1); CHECK(load(0x1f8000) != FAIL); ios_pool_child_boot_set(0);
    /* plenty of room: the first try serves it, the reserve is not involved */
    jit_pool_offset = 0x1000000; CHECK(load(0x48000) == 0x1000000);
    /* Demon Slayer's steamclient64.dll (0.2.216): 24.8 MB wanted, 32.3 MB left */
    jit_pool_size = ios_jit_pool_size_global = 0x1e320000; ios_jit_tail_reserved = 0x400c000; jit_pool_offset = 0x182d0000;
    CHECK((load(0x18c0000) != FAIL) == (lend || !kept));
    /* a hole in the way: the retry is judged by where the bump would really land */
    jit_pool_offset = 0x1a200000; ios_jit_hole_off_eff = 0x1a210000; ios_jit_hole_end_eff = 0x1a310000;
    CHECK(load(0x100000) == FAIL);
    return 0;
}
'''
with tempfile.TemporaryDirectory(prefix='madeira-reserve-lend-') as d:
    c, exe = os.path.join(d, 't.c'), os.path.join(d, 't')
    Path(c).write_text(harness)
    subprocess.run(['cc', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function', '-fsanitize=address,undefined',
                    '-pthread', c, '-o', exe], check=True)
    for lend, kept in (('', ''), ('0', ''), ('1', ''), ('1', '0'), ('', '0')):
        env = {k: v for k, v in os.environ.items() if not k.startswith('MADEIRA_')}
        if lend: env['MADEIRA_POOL_RESERVE_LEND'] = lend
        if kept: env['MADEIRA_POOL_CHILD_RESERVE'] = kept
        subprocess.run([exe, lend or '-', kept or '-'], check=True, env=env)
print('PASS: off refuses as before; on loads the refused images from the reserve; child boot, oversize and holes unchanged')
