#!/usr/bin/env python3
"""[pool-b-hold] the image-load constructor (JITAllocator.c madeira_early_va_claim) holds the run above the
mapping the first placeholder ended at (the main thread's stack), below 0x180000000, for pool-split's region B;
StikJITHelper releases it with the first placeholder. Default OFF (madeira.cfg pool-b-hold = 1 turns it on).
Compiles the production constructor against a mock VM map and runs it on the Halo MCC 0.2.183 layout and edge
cases. Needs python3 and a C compiler."""
import subprocess, sys, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[2]
c = (root / 'app/Madeira/JITAllocator.c').read_text()
h = (root / 'app/Madeira/JITAllocator.h').read_text()
sw = (root / 'app/Madeira/StikJITHelper.swift').read_text()
fn = c[c.index('__attribute__((constructor(101), used)) static void madeira_early_va_claim(void)'):]
fn = fn[:fn.index('\n}\n') + 3].replace('__attribute__((constructor(101), used)) static', 'static')
marker = c[c.index('static int madeira_poolb_marker_path('):c.index('__attribute__((constructor(101), used)) static void madeira_early_va_claim(void)')]
bad = 0
def check(ok, text):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + text); bad += not ok

check('madeira_cfg_bool("pool-b-hold", 0)' in fn, 'default OFF: madeira_cfg_bool("pool-b-hold", 0)')
check('madeira_early_poolb_base, madeira_early_poolb_size' in h, 'JITAllocator.h exports the held run for Swift')

prog = r'''
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <fcntl.h>
typedef unsigned long vm_address_t, vm_size_t; typedef unsigned natural_t, mach_msg_type_number_t; typedef int kern_return_t;
typedef struct { unsigned user_tag; int protection; } vm_region_submap_info_data_64_t;
typedef void *vm_region_recurse_info_t;
#define KERN_SUCCESS 0
#define VM_FLAGS_FIXED 0
#define VM_PROT_NONE 0
#define VM_REGION_SUBMAP_INFO_COUNT_64 1
static int mach_task_self(void) { return 0; }
struct reg { unsigned long b, s; unsigned tag; };
static struct reg m[64]; static int n;
static void add(unsigned long b, unsigned long s, unsigned tag) { m[n].b = b; m[n].s = s; m[n].tag = tag; n++; }
static int vm_allocate(int t, vm_address_t *a, vm_size_t s, int f) {
    for (int i = 0; i < n; i++) if (*a < m[i].b + m[i].s && m[i].b < *a + s) return 3;
    add(*a, s, 0); return 0; }
static int vm_protect(int t, vm_address_t a, vm_size_t s, int x, int p) { return 0; }
static int vm_region_recurse_64(int t, vm_address_t *a, vm_size_t *s, natural_t *d, vm_region_recurse_info_t i, mach_msg_type_number_t *c) {
    int best = -1;
    for (int k = 0; k < n; k++) if (m[k].b + m[k].s > *a && (best < 0 || m[k].b < m[best].b)) best = k;
    if (best < 0) return 1;
    *a = m[best].b; *s = m[best].s; ((vm_region_submap_info_data_64_t *)i)->user_tag = m[best].tag;
    ((vm_region_submap_info_data_64_t *)i)->protection = 3; return 0; }
static int cfg_on;
static int madeira_cfg_bool(const char *k, int def) { return strcmp(k, "pool-b-hold") ? def : (cfg_on < 0 ? def : cfg_on); }
unsigned long madeira_early_window_base, madeira_early_window_size, madeira_early_pool_base, madeira_early_pool_size;
unsigned long madeira_early_intruder_base, madeira_early_intruder_size, madeira_early_poolb_base, madeira_early_poolb_size;
unsigned madeira_early_intruder_tag, madeira_early_intruder_prot, madeira_early_poolb_state;
struct madeira_win_occ { unsigned long base, size; unsigned tag, prot; };
struct madeira_win_occ madeira_early_win_occ[6]; int madeira_early_win_occ_n;
static int madeira_cfg__dir(char *o, size_t c) { (void)c; strcpy(o, getenv("DOCS")); return 1; }
''' + marker + fn + r'''
static void reset(int on) {
    n = 0; cfg_on = on;
    madeira_early_window_base = madeira_early_window_size = madeira_early_pool_base = madeira_early_pool_size = 0;
    madeira_early_intruder_base = madeira_early_intruder_size = madeira_early_poolb_base = madeira_early_poolb_size = 0; madeira_early_poolb_state = 0;
    add(0x100000000ul, 0x20000000ul, 0);          /* app image + low allocations, below the window */
}
#define EXPECT(c, code) do { if (!(c)) { printf("case %d: base=0x%lx size=%luMB pool=0x%lx+%luMB\n", code, \
    madeira_early_poolb_base, madeira_early_poolb_size >> 20, madeira_early_pool_base, madeira_early_pool_size >> 20); return code; } } while (0)
int main(void) {
    /* 1. Halo MCC 0.2.183: the placeholder ends at the main thread's stack 0x16ee7c000 (1MB, tag 30). */
    reset(-1); add(0x16ee7c000ul, 1ul << 20, 30);
    madeira_early_va_claim();
    EXPECT(madeira_early_pool_size && madeira_early_intruder_base == 0x16ee7c000ul, 10);
    EXPECT(madeira_early_poolb_base == 0 && madeira_early_poolb_state == 0, 11);    /* default off: nothing held */
    reset(1); add(0x16ee7c000ul, 1ul << 20, 30);
    madeira_early_va_claim();
    EXPECT(madeira_early_poolb_base == 0x16f000000ul && madeira_early_poolb_size == (272ul << 20) && madeira_early_poolb_state == 1, 12);   /* up to 0x180000000 */
    /* the 223MB mapping can no longer land at 0x16f7b0000 */
    { vm_address_t a = 0x16f7b0000ul; EXPECT(vm_allocate(0, &a, 223ul << 20, 0) != 0, 13); }
    /* 1b. the real stack: 16KB guard + 8MB stack + 1MB strings (tag 30, 3 regions), crossing 0x16f000000 */
    reset(1); add(0x16ee7c000ul, 16ul << 10, 30); add(0x16ee80000ul, 8ul << 20, 30); add(0x16f680000ul, 1ul << 20, 30);
    madeira_early_va_claim();
    EXPECT(madeira_early_intruder_base == 0x16ee7c000ul && madeira_early_intruder_size == (16ul << 10), 14);
    EXPECT(madeira_early_poolb_base == 0x170000000ul && madeira_early_poolb_size == (256ul << 20) && madeira_early_poolb_state == 1, 15);
    { vm_address_t a = 0x16f7b0000ul; EXPECT(vm_allocate(0, &a, 223ul << 20, 0) != 0, 16); }
    /* 1c. a small mapping between the stack and the run: skipped (one more region up) */
    reset(1); add(0x16ee7c000ul, 1ul << 20, 30); add(0x16f100000ul, 1ul << 20, 1); madeira_early_va_claim();
    EXPECT(madeira_early_poolb_base == 0x170000000ul && madeira_early_poolb_size == (256ul << 20), 17);
    /* 1d. Dave the Diver 183: the placeholder ends at a tag-1 (malloc) region, not the stack: same hold */
    reset(1); add(0x16ee7c000ul, 1ul << 20, 1); madeira_early_va_claim();
    EXPECT(madeira_early_intruder_base == 0x16ee7c000ul && madeira_early_poolb_base == 0x16f000000ul && madeira_early_poolb_size == (272ul << 20) && madeira_early_poolb_state == 1, 18);
    /* 2. pool-b-hold = 0 explicitly */
    reset(0); add(0x16ee7c000ul, 1ul << 20, 30); madeira_early_va_claim();
    EXPECT(madeira_early_poolb_base == 0, 20);
    /* 3. another mapping 40MB above the stack: less than 64MB below it, so the run above it is held */
    reset(1); add(0x16ee7c000ul, 1ul << 20, 30); add(0x171800000ul, 16ul << 20, 1); madeira_early_va_claim();
    EXPECT(madeira_early_poolb_base == 0x173000000ul && madeira_early_poolb_size == (208ul << 20), 30);  /* the next run up */
    /* 4. a mapping 100MB above the stack: holds 96MB (16MB steps), below it */
    reset(1); add(0x16ee7c000ul, 1ul << 20, 30); add(0x175400000ul, 16ul << 20, 1); madeira_early_va_claim();
    EXPECT(madeira_early_poolb_base == 0x16f000000ul && madeira_early_poolb_size == (96ul << 20), 40);
    /* 5. stack high (0x17c000000): less than 64MB to 0x180000000, nothing held */
    reset(1); add(0x17c000000ul, 1ul << 20, 30); madeira_early_va_claim();
    EXPECT(madeira_early_poolb_base == 0 && madeira_early_poolb_state == 2, 50);   /* on, nothing held: logged */
    /* 6. early-pool-above (no run above the window; the placeholder went above the blocker): nothing held */
    reset(1); add(0x14bd00000ul, 1ul << 20, 1); add(0x190000000ul, 1ul << 20, 30); madeira_early_va_claim();
    EXPECT(madeira_early_pool_base > 0x14bd00000ul && madeira_early_poolb_base == 0 && madeira_early_poolb_state == 3, 60);
    /* 7. the stack lies in a pool-sized run (low stack): the hold starts above the placeholder only */
    reset(1); add(0x158000000ul, 1ul << 20, 30); madeira_early_va_claim();
    EXPECT(madeira_early_pool_base == 0x148000000ul, 70);
    EXPECT(madeira_early_poolb_base == 0x159000000ul && madeira_early_poolb_size == (512ul << 20), 71);
    EXPECT(madeira_early_poolb_base >= madeira_early_pool_base + madeira_early_pool_size, 72);
    /* 8. [pool-b-hold-next] Black Ops III, 0.3.13, iPhone18,2: stack 0x16cea4000, a mapping that later takes the room up to
     * 0x17768c000. No marker: nothing held. The game asked: held at every image load until another game takes it away. */
#define BO3() do { add(0x16cea4000ul, 16ul << 10, 30); add(0x16cea8000ul, 0x2158000ul, 30); } while (0)
    { vm_address_t a = 0x170000000ul;
      reset(-1); BO3(); madeira_early_va_claim(); EXPECT(madeira_early_poolb_state == 0 && !vm_allocate(0, &a, 0x768c000ul, 0), 80);
      EXPECT(madeira_early_poolb_next_launch(1) == 1, 81);
      for (int i = 0; i < 2; i++) { reset(-1); BO3(); madeira_early_va_claim();
        EXPECT(madeira_early_poolb_state == 1 && madeira_early_poolb_base == 0x16f000000ul && madeira_early_poolb_size == (272ul << 20), 82);
        EXPECT(vm_allocate(0, &a, 0x768c000ul, 0) != 0, 83); }
      reset(0); BO3(); madeira_early_va_claim(); EXPECT(madeira_early_poolb_state == 0, 84);          /* pool-b-hold = 0 wins */
      EXPECT(madeira_early_poolb_next_launch(0) == 0, 85);                                          /* another game started */
      reset(-1); BO3(); madeira_early_va_claim(); EXPECT(madeira_early_poolb_state == 0, 86);
      EXPECT(madeira_early_poolb_next_launch(0) == 0, 87); setenv("DOCS", "/nonexistent", 1);         /* no folder: no marker, no crash */
      EXPECT(madeira_early_poolb_next_launch(1) == 0, 88); }
    puts("ok"); return 0;
}
'''
with tempfile.TemporaryDirectory() as t:
    src = Path(t) / 'p.c'; src.write_text(prog); exe = Path(t) / 'p'
    r = subprocess.run(['cc', '-O1', '-g', '-fsanitize=address,undefined', '-o', str(exe), str(src)], capture_output=True, text=True)
    if r.returncode:
        print(r.stderr); sys.exit(1)
    r = subprocess.run([str(exe)], capture_output=True, text=True, env={**__import__('os').environ, 'DOCS': t})
    check(r.returncode == 0 and 'ok' in r.stdout, 'constructor on a mock VM map: off by default; Halo layout holds the run above the stack '
          '(also with guard + stack + strings crossing the 16MB boundary; the 223MB mapping cannot land at 0x16f7b0000); '
          'skips small mappings to the next run; state 2 when on but nothing fits; never in the early-pool-above case; '
          'never below the placeholder; a game that asks gets it at the next image loads, any other game ends that ' + (r.stdout.strip() if r.returncode else ''))

i_ask = sw.index('madeira_early_poolb_next_launch(holdNext ? 1 : 0)')
check('MadeiraConfig.early("MADEIRA_POOL_B_HOLD_NEXT", old: nil)' in sw and i_ask < sw.index('vm_deallocate(mach_task_self_, earlyPoolBase'),
      'every pool request leaves or removes the marker; only env.MADEIRA_POOL_B_HOLD_NEXT = 1 leaves it')
# Swift: release with the first placeholder, before the pool request; not again on a later launch.
i_rel = sw.index('vm_deallocate(mach_task_self_, earlyPoolBase, vm_size_t(earlyPoolSize))')
i_b = sw.index('vm_deallocate(mach_task_self_, vm_address_t(madeira_early_poolb_base)')
i_again = sw.index('was released by an earlier pool request in this run; not unmapped again')
i_else = sw.index('ml1040: no early pool placeholder was obtained')
check(i_again < i_rel < i_b < i_else, 'StikJITHelper releases the held run only in the first-release branch, right after the placeholder')
check('[pool-b-hold] rev=pool-b-hold-2 released' in sw and 'madeira_early_poolb_state == 2' in sw and 'madeira_early_poolb_state == 3' in sw, 'the release is logged, and so is "on, but nothing was held"')
check('pool-b-hold = 0 turns this off' not in sw + c, 'no stale "pool-b-hold = 0 turns this off" text (default is OFF)')
sys.exit(1 if bad else 0)
