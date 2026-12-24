#!/usr/bin/env python3
"""The ml1439 command-buffer composition table, compiled and hammered on the host.

`[perf] ml1439 slow command buffer: ... 3 lists, 412 commands` is only useful if
that composition belongs to the buffer it names. The table is a fixed 64-slot
ring written by the submission path and read by whichever thread retires a slow
buffer, so the failure mode is not a crash: it is a plausible-looking report
attached to the wrong submission, which would send the investigation at the
wrong command buffer entirely.

So the table is extracted from madeira_d3d12.c verbatim and run against
concurrent writers and readers. Every record carries a self-consistency
invariant (lists == cb - 1000 and cmds == lists * 10 + 1); a torn or
misattributed read breaks it and fails the check.

The two things this pins, both of which were bugs in the first version:

1. **Writer exclusion.** Two writers 64 apart land on the same slot. Without one
   global spin, the second writer's opening increment makes the sequence counter
   EVEN in the middle of the first writer's store -- precisely the state readers
   accept -- so a reader can take a half-old/half-new record.
2. **Reader validation.** The reader re-checks the sequence after copying and
   reports "unknown" rather than the record it just read if the slot changed
   underneath it.
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[2]
src = root / "madeira-d3d12/src/pe/madeira_d3d12.c"

failures = []


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + (f" -- {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


text = src.read_text()

# Extract the region verbatim: the record struct, the table, and both functions.
m = re.search(r"struct mad_cbmeta \{.*?\nstatic int mad_cbmeta_take\(obj_handle_t cb, struct mad_cbmeta \*out\) \{.*?\n\}\n",
              text, re.S)
check("the cbmeta region exists in madeira_d3d12.c", m is not None)
if not m:
    print("\ncannot continue without the region")
    raise SystemExit(1)
region = m.group(0)

check("both sides take the same lock",
      region.count("mad_cbmeta_lock_acq();") == 2 and region.count("mad_cbmeta_lock_rel();") == 3,
      f"acq={region.count('mad_cbmeta_lock_acq();')} rel={region.count('mad_cbmeta_lock_rel();')}")
check("the reader returns its result through caller storage, never a shared static",
      "static struct mad_cbmeta out" not in region and "struct mad_cbmeta *out" in region)
check("a consumed record cannot be reported twice", "m->cb = 0;" in region)
check("an unknown buffer is reported as unknown, not guessed", "return 0;" in region)

harness = r"""
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
typedef long LONG;
typedef unsigned long long UINT64;
typedef unsigned long long obj_handle_t;
#define YieldProcessor() __asm__ __volatile__("" ::: "memory")
static LONG InterlockedIncrement(LONG *p) { return __sync_add_and_fetch(p, 1); }
static LONG InterlockedExchange(LONG *p, LONG v) { return __sync_lock_test_and_set(p, v); }
static LONG InterlockedCompareExchange(LONG *p, LONG v, LONG c) { return __sync_val_compare_and_swap(p, c, v); }

__REGION__

#define N_ITEMS 200000
#define N_THREADS 4
/* A SMALL cb space on purpose. Readers only ever exercise the write window when
   they find the record being written; with a 80k-wide cb space a random reader
   matched a live slot about 0.08% of the time and the test passed even with the
   writer's store outside its write window -- i.e. it was vacuous on the one
   thing it exists to check. 64 distinct cbs against 64 slots keeps every slot
   hot and every take a real lookup. */
#define CB_BASE 1000
#define CB_SPAN 64
static volatile int bad, miss, hit;

/* cb -> (lists, cmds) is a total function, so ANY record that is returned must
   satisfy it. That is what turns "wrong submission attributed" into a detected
   failure instead of a believable log line. */
static void verify(struct mad_cbmeta *r) {
    unsigned expect_lists = (unsigned)(r->cb - CB_BASE);
    UINT64 expect_cmds = (UINT64)expect_lists * 10 + 1;
    if (r->lists != expect_lists || r->cmds != expect_cmds) {
        __sync_fetch_and_add(&bad, 1);
    }
}

static void *writer(void *arg) {
    unsigned seed = (unsigned)(long)arg * 7919u + 13u;
    for (long i = 0; i < N_ITEMS; i++) {
        unsigned lists = rand_r(&seed) % CB_SPAN;
        obj_handle_t cb = (obj_handle_t)(CB_BASE + lists);
        mad_cbmeta_put(cb, lists, (UINT64)lists * 10 + 1);
    }
    return NULL;
}

static void *reader(void *arg) {
    unsigned seed = (unsigned)(long)arg;
    for (long i = 0; i < N_ITEMS * 2; i++) {
        obj_handle_t cb = (obj_handle_t)(CB_BASE + rand_r(&seed) % CB_SPAN);
        struct mad_cbmeta rec;
        if (mad_cbmeta_take(cb, &rec)) { __sync_fetch_and_add(&hit, 1); verify(&rec); }
        else __sync_fetch_and_add(&miss, 1);
    }
    return NULL;
}

int main(void) {
    pthread_t w[N_THREADS], r[N_THREADS];
    for (long i = 0; i < N_THREADS; i++) pthread_create(&w[i], NULL, writer, (void *)i);
    for (long i = 0; i < N_THREADS; i++) pthread_create(&r[i], NULL, reader, (void *)(i + 77));
    for (int i = 0; i < N_THREADS; i++) pthread_join(w[i], NULL);
    for (int i = 0; i < N_THREADS; i++) pthread_join(r[i], NULL);
    printf("hits=%d misses=%d violations=%d\n", hit, miss, bad);
    return bad ? 1 : 0;
}
""".replace("__REGION__", region)

with tempfile.TemporaryDirectory() as td:
    c = Path(td) / "t.c"
    c.write_text(harness)
    exe = Path(td) / "t"
    r = subprocess.run(["cc", "-O1", "-pthread", "-o", str(exe), str(c)],
                       capture_output=True, text=True)
    check("the extracted region compiles standalone", r.returncode == 0, r.stderr[-800:])
    if r.returncode == 0:
        run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120)
        check("no reader ever saw a torn or misattributed record",
              run.returncode == 0 and "violations=0" in run.stdout, run.stdout.strip())
        check("readers did return records (the test is not vacuous)",
              bool(re.search(r"hits=[1-9]", run.stdout)), run.stdout.strip())

if failures:
    print(f"\n{len(failures)} check(s) failed")
    raise SystemExit(1)
print("\nall checks passed")
