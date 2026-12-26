#!/usr/bin/env python3
"""pool-room: the unused code pool is given back to iOS and taken into use again before it is handed out.

Compiles the real pool_room_ios.h and the real pool allocator against a pool mapped twice (RX read-only, RW). A model of
iOS drops every page that is given back and clean. Checks: nothing in use is ever dropped, a page in use keeps what was
written through RW, the holes of a split pool are never touched, off changes nothing, and the off-fix line.
A host model, not a device test: that the pages stay executable can only be seen on an iPhone."""
from pathlib import Path
import os, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
header = root / 'build/ntdll-unix/pool_room_ios.h'
source = (root / 'build/ntdll-unix/virtual_ios.c').read_text(encoding='utf-8', errors='replace')


def function(signature):
    start = source.index(signature)
    return source[start:source.index('\n}', start) + 2] + '\n'


# Where the hooks sit in the real file.
alloc = function('static size_t ios_pool_alloc_range_ex(')
assert alloc.index('ios_pool_room_claim( off, alloc_size );') < alloc.rindex('pthread_mutex_unlock( &ios_pool_lock );')
warmer = function('static void *ios_pool_warmer_thread(')
for loop in ('for (o = 0; o < head; o += 0x4000)', 'for (o = total - tail; o < total; o += 0x4000)'):
    assert warmer.count(loop) == 2 and warmer.count(loop + ' { if (IOS_POOL_IN_HOLE(o) || ios_pool_room_idle(o)) continue;') == 2
assert source.index('jit_pool_size = ') < source.index('ios_pool_room_init( jit_pool_size, jit_pool_offset );')
fresh = source.index('else ios_pool_room_claim( pool_tail_off, alloc_size );')
assert 'rw_words[i] = 0xd503201fu' in source[fresh:fresh + 300], 'claimed before the fill'

start = source.index('static __thread int ios_pool_child_boot;')
reserve = source[start:source.index('static int ios_pool_grace_steps(', start)]
grace = source[source.index('static __thread int ios_pool_under_vmutex;'):start]
grace = grace[:grace.index('\n') + 1]
steps = function('static int ios_pool_grace_steps(')
helpers = ''.join(function(s) for s in (
    'static size_t ios_pool_hole_head_place(', 'static size_t ios_pool_holes_head_place(',
    'static int ios_pool_skip_pieces(', 'static int ios_pool_best_fit(', 'static int ios_pool_keep_big('))
hole = source[source.index('#define IOS_POOL_IN_HOLE(o)'):]
hole = hole[:hole.index('\n\n')] + '\n'

harness = r'''
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "failed line %d: %s\n", __LINE__, #c); exit(1); } } while (0)
#define PAGE 0x4000
#define POOL ((size_t)208 << 20)
#define PAGES (POOL / PAGE)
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
static size_t jit_pool_offset, ios_jit_tail_reserved, ios_jit_hole_off_eff, ios_jit_hole_end_eff, ios_jit_hole_off, ios_jit_hole_end;
static size_t ios_jit_hole2_off, ios_jit_hole2_end, ios_pool_big_off, ios_pool_big_size;
static int ios_pool_big_taken;
static time_t ios_pool_big_freed_at;
static pthread_mutex_t ios_pool_lock = PTHREAD_MUTEX_INITIALIZER;
static void *ios_jit_rx_base_global, *ios_jit_rw_base_global;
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

/* The model of iOS: which pages are given back, and a drop of all of them. */
static int fd, madvise_calls;
static unsigned char given[PAGES];
typedef struct { unsigned long long phys_footprint; } task_vm_info_data_t;
typedef unsigned mach_msg_type_number_t; typedef void *task_info_t;
#define TASK_VM_INFO_COUNT 1
#define TASK_VM_INFO 22
#define KERN_SUCCESS 0
#define mach_task_self() 0
static int task_info(int t, int f, task_info_t i, mach_msg_type_number_t *c)
{
    size_t p, n = 0;
    (void)t; (void)f; (void)c;
    for (p = 0; p < PAGES; p++) n += !given[p];
    ((task_vm_info_data_t *)i)->phys_footprint = (unsigned long long)n * PAGE;
    return 0;
}
static int ios_madvise(void *addr, size_t size, int advice)
{
    size_t off = (char *)addr - (char *)ios_jit_rw_base_global, p;
    CHECK(advice == 7 || advice == 8);
    CHECK(off < POOL && off + size <= POOL && !(off % PAGE) && !(size % PAGE));   /* the writable side only */
    madvise_calls++;
    for (p = off / PAGE; p < (off + size) / PAGE; p++)
    {
        size_t o = p * PAGE;
        CHECK(!(o >= ios_jit_hole_off && o < ios_jit_hole_end));
        given[p] = advice == 7;
    }
    return 0;
}
static void ios_takes_all(void)
{
    size_t p;
    for (p = 0; p < PAGES; p++)
        if (given[p]) CHECK(!fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, p * PAGE, PAGE));
}
#define madvise ios_madvise
''' + hole + '#include "' + str(header) + '"\n' + grace + reserve + steps + helpers + alloc + r'''
#undef madvise
static size_t count_given(void) { size_t p, n = 0; for (p = 0; p < PAGES; p++) n += given[p]; return n; }
static unsigned char *rx(size_t o) { return (unsigned char *)ios_jit_rx_base_global + o; }
static unsigned char *rw(size_t o) { return (unsigned char *)ios_jit_rw_base_global + o; }
/* the FEX buffer path: a fresh piece from the tail */
static size_t tail_carve(size_t size)
{
    size_t off = (ios_jit_tail_reserved += size, POOL - ios_jit_tail_reserved);
    if (ios_pool_room_mode() != 2) ios_pool_room_claim(off, size);
    return off;
}
int main(int argc, char **argv)
{
    int mode = atoi(argv[1]), split = argc > 2 && argv[2][0] == 's';
    size_t o, a, b, c, first = 0x10000, holes = 0;

    CHECK((fd = memfd_create("pool", 0)) >= 0 && !ftruncate(fd, POOL));
    ios_jit_rw_base_global = mmap(0, POOL, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    ios_jit_rx_base_global = mmap(0, POOL, PROT_READ, MAP_SHARED, fd, 0);
    CHECK(ios_jit_rw_base_global != MAP_FAILED && ios_jit_rx_base_global != MAP_FAILED);
    ios_jit_pool_size_global = POOL;
    for (o = 0; o < POOL; o += PAGE) *rw(o) = 0x69;      /* the debugger's approval */
    memset(rw(0), 0xab, first); jit_pool_offset = first;
    if (split)
    {
        ios_jit_hole_off = ios_jit_hole_off_eff = (size_t)48 << 20; ios_jit_hole_end = ios_jit_hole_end_eff = (size_t)80 << 20;
        holes = ios_jit_hole_end - ios_jit_hole_off;
        CHECK(!mprotect(rw(ios_jit_hole_off), holes, PROT_NONE));      /* a touch there ends the test */
        CHECK(!mprotect(rx(ios_jit_hole_off), holes, PROT_NONE));
    }
    ios_pool_room_init(POOL, jit_pool_offset);
    if (!mode) CHECK(!madvise_calls && !ios_pool_room_used && !ios_pool_room_idle(POOL - PAGE));
    else CHECK(count_given() == (POOL - first - holes) / PAGE);
    ios_takes_all();
    CHECK(*rx(0) == 0xab && *rx(first - 1) == 0xab);

    /* an image, two code buffers: iOS may take back everything else at any moment, never these */
    CHECK((a = ios_pool_alloc_range_ex(0x123000, POOL, (size_t)-1, 0, 1)) == first);
    CHECK(!ios_pool_room_idle(a) && !ios_pool_room_idle(a + 0x122fff));
    memset(rw(a), 0xcd, 0x123000);
    b = tail_carve(0x1000000); c = tail_carve(0x400000);
    if (mode == 2)
    {
        CHECK(ios_pool_room_idle(b) && given[b / PAGE]);
        *rw(b) = 0x5a; given[b / PAGE] = 0;                /* a write makes it an ordinary page again, in iOS too */
        ios_pool_room_claim(b, 0x1000000);                /* the same buffer handed out a second time */
        CHECK(!ios_pool_room_idle(b) && *rx(b) == 0x5a);
    }
    else CHECK(!ios_pool_room_idle(b) && !ios_pool_room_idle(c + 0x3fffff));
    memset(rw(b), 0x11, 0x1000000);
    ios_takes_all();
    for (o = 0; o < 0x123000; o++) CHECK(*rx(a + o) == 0xcd);
    for (o = 0; o < 0x1000000; o += 512) CHECK(*rx(b + o) == 0x11);

    /* a claim over pages already in use, and one outside the pool, change nothing */
    ios_pool_room_claim(a, 0x123000); ios_pool_room_claim(POOL + PAGE, PAGE); ios_pool_room_claim((size_t)-PAGE, PAGE * 4);
    CHECK(*rx(a) == 0xcd && *rx(b) == 0x11);

    /* the line that offers it: only when off, near the limit and with much unused */
    ios_pool_room_report(1, (size_t)90 << 20, 3900, 100);
    ios_pool_room_report(2, (size_t)160 << 20, 2000, 2000);
    ios_pool_room_report(3, (size_t)160 << 20, 3000, -1);
    fprintf(stderr, "--\n");
    ios_pool_room_report(4, (size_t)160 << 20, 3500, 500);
    ios_pool_room_report(5, (size_t)160 << 20, 3500, 500);
    return 0;
}
'''
with tempfile.TemporaryDirectory(prefix='madeira-pool-room-') as d:
    c, exe = os.path.join(d, 't.c'), os.path.join(d, 't')
    Path(c).write_text(harness)
    subprocess.run(['cc', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function', '-fsanitize=address,undefined',
                    '-pthread', c, '-o', exe], check=True)
    for mode in '', '0', '1', '2':
        for shape in 'whole', 'split':
            env = {k: v for k, v in os.environ.items() if not k.startswith('MADEIRA_')}
            if mode: env['MADEIRA_POOL_ROOM'] = mode
            run = subprocess.run([exe, mode or '0', shape], env=env, capture_output=True, text=True)
            assert run.returncode == 0, (mode, shape, run.stderr[-1500:])
            before, after = run.stderr.split('--\n')
            if mode in ('', '0'):
                assert 'pool-room' not in before and '[off-fix]' not in before, before
                assert after.count('(env.MADEIRA_POOL_ROOM = ') == 1 and after.startswith('[off-fix] 160 MB of code memory'), after
            else:
                assert '[pool-room] rev=pool-room-1 mode=%s: %d MB of 208 MB' % (mode, 207 if shape == 'whole' else 175) in before, before
                assert 'errno=0' in before and '[off-fix]' not in run.stderr
print('PASS: pool-room: given back once, back in use before it is handed out, holes untouched, off changes nothing')
