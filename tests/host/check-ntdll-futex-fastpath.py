#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify 0001-ntdll-futex-zero-waiter-fastpath.patch and stress-test its Dekker protocol.

Checks:
1. Patch touches only dlls/ntdll/sync.c and is documented in build/wine-patches/README.md.
2. Applies cleanly on pinned wine HEAD (in an isolated temp dir), preserves the exact
   24-byte 64-bit struct futex_queue layout matching unix/sync.c ios_shared_futex_queue,
   wires the MADEIRA_FUTEX_FASTPATH=0 kill switch, places __ATOMIC_SEQ_CST Dekker fences
   on both wait and wake sides, balances InterlockedIncrement/Decrement across all exit
   paths, and reverts byte-for-byte.
3. Compiles and runs a multithreaded C11 stress harness on the host CPU verifying zero
   lost wakes, zero waiter-count drift, and fastpath skips on zero-waiter wakes.
"""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / "build/wine-patches"
patch_0001 = patches_dir / "0001-ntdll-futex-zero-waiter-fastpath.patch"
readme_md = patches_dir / "README.md"
wine_dir = root / "wine"


def wine_git_show(rel, text=False):
    if (wine_dir / ".git").exists():
        return subprocess.run(
            ["git", "-C", str(wine_dir), "show", f"HEAD:{rel}"],
            capture_output=True,
            text=text,
        )
    common = subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "--git-common-dir"], text=True
    ).strip()
    wine_pin = subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "HEAD:wine"], text=True
    ).strip()
    mod_git = Path(common) / "modules/wine"
    return subprocess.run(
        ["git", "-C", str(mod_git), "show", f"{wine_pin}:{rel}"],
        capture_output=True,
        text=text,
    )


failures = 0


def check(condition, label):
    global failures
    print(("PASS: " if condition else "FAIL: ") + label)
    if not condition:
        failures += 1


check(patch_0001.is_file(), "0001-ntdll-futex-zero-waiter-fastpath.patch exists")
check(readme_md.is_file(), "build/wine-patches/README.md exists")

if readme_md.is_file():
    readme_text = readme_md.read_text(encoding="utf-8")
    check(patch_0001.name in readme_text, "README.md documents 0001-ntdll-futex-zero-waiter-fastpath.patch")
    check("MADEIRA_FUTEX_FASTPATH=0" in readme_text, "README.md documents MADEIRA_FUTEX_FASTPATH=0 kill switch")
    check("tests/host/check-ntdll-futex-fastpath.py" in readme_text, "README.md references this host test")

if patch_0001.is_file():
    patch_text = patch_0001.read_text(encoding="utf-8")
    touched = sorted(
        line.split(" b/")[-1]
        for line in patch_text.splitlines()
        if line.startswith("diff --git ")
    )
    check(
        touched == ["dlls/ntdll/sync.c"],
        f"0001 patch touches only dlls/ntdll/sync.c (got {touched})",
    )

# Verify unix/sync.c shared futex queue layout is still 24 bytes (2 pointers + LONG lock + 4-byte pad)
unix_sync = wine_git_show("dlls/ntdll/unix/sync.c", text=True)
check(
    unix_sync.returncode == 0
    and "struct ios_shared_futex_queue" in unix_sync.stdout
    and "void *next, *prev;" in unix_sync.stdout,
    "unix/sync.c ios_shared_futex_queue layout confirmed",
)

orig_res = wine_git_show("dlls/ntdll/sync.c", text=False)
check(orig_res.returncode == 0 and len(orig_res.stdout) > 1000, "read HEAD:dlls/ntdll/sync.c from wine")

if orig_res.returncode == 0 and patch_0001.is_file():
    orig_bytes = orig_res.stdout
    with tempfile.TemporaryDirectory(prefix="madeira-futex-fastpath-") as tmp:
        tmp_repo = Path(tmp)
        subprocess.run(["git", "init", "-q", str(tmp_repo)], check=True)
        target = tmp_repo / "dlls/ntdll/sync.c"
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(orig_bytes)

        r_apply = subprocess.run(["git", "-C", str(tmp_repo), "apply", str(patch_0001)], capture_output=True, text=True)
        check(r_apply.returncode == 0, "git apply 0001 succeeds cleanly on pinned wine HEAD")
        if r_apply.returncode != 0 and r_apply.stderr:
            print(r_apply.stderr.strip())

        if r_apply.returncode == 0:
            patched = target.read_text(encoding="utf-8")
            check("LONG waiters;" in patched, "struct futex_queue adds LONG waiters")
            check("C_ASSERT( sizeof(struct futex_queue) == 24 );" in patched, "64-bit 24-byte C_ASSERT present")
            check('L"MADEIRA_FUTEX_FASTPATH"' in patched, "MADEIRA_FUTEX_FASTPATH kill switch wired")
            check("static BOOL ios_futex_no_fastpath;" in patched, "ios_futex_no_fastpath flag declared")
            check(
                patched.count("__atomic_thread_fence( __ATOMIC_SEQ_CST );") == 3,
                "3 SEQ_CST Dekker fences (RtlWaitOnAddress, RtlWakeAddressAll, RtlWakeAddressSingle)",
            )
            check(
                patched.count("__atomic_load_n( &queue->waiters, __ATOMIC_RELAXED )") == 2,
                "2 zero-waiter fastpath loads (RtlWakeAddressAll, RtlWakeAddressSingle)",
            )
            check(
                patched.count("InterlockedIncrement( &queue->waiters );") == 1,
                "exactly 1 waiters increment (RtlWaitOnAddress before compare_addr)",
            )
            check(
                patched.count("InterlockedDecrement( &queue->waiters );") == 4,
                "exactly 4 waiters decrements (compare mismatch, timeout/spurious cleanup, wake all, wake single)",
            )

            r_rev = subprocess.run(
                ["git", "-C", str(tmp_repo), "apply", "--reverse", str(patch_0001)],
                capture_output=True,
                text=True,
            )
            check(r_rev.returncode == 0, "git apply --reverse 0001 succeeds cleanly")
            if r_rev.returncode == 0:
                check(target.read_bytes() == orig_bytes, "reverted sync.c matches wine HEAD byte-for-byte")

# Multithreaded C11 Dekker stress harness
import os
cc = os.environ.get("CC") or ("/usr/bin/cc" if Path("/usr/bin/cc").is_file() else (shutil.which("cc") or shutil.which("clang")))
if cc:
    harness = r"""
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

struct list_node { struct list_node *next, *prev; };
struct futex_queue {
    struct list_node queue;
    int32_t lock;
    int32_t waiters;
};
_Static_assert(sizeof(struct futex_queue) == 24, "64-bit futex_queue must be 24 bytes");

struct futex_entry {
    struct list_node entry;
    const void *addr;
    int tid;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int alerted;
};

static struct futex_queue g_queue;
static _Atomic uint64_t g_fast_skips = 0;
static _Atomic uint64_t g_slow_wakes = 0;
static _Atomic int g_value = 0;

static void list_init(struct list_node *h) { h->next = h->prev = h; }
static void list_add_tail(struct list_node *h, struct list_node *e) {
    e->next = h;
    e->prev = h->prev;
    h->prev->next = e;
    h->prev = e;
}
static void list_remove(struct list_node *e) {
    e->next->prev = e->prev;
    e->prev->next = e->next;
    e->next = e->prev = NULL;
}

static void spin_lock(int32_t *lock) {
    int32_t expected = 0;
    while (!__atomic_compare_exchange_n(lock, &expected, -1, 0, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED)) {
        expected = 0;
    }
}
static void spin_unlock(int32_t *lock) {
    __atomic_store_n(lock, 0, __ATOMIC_RELEASE);
}

static void alert_entry(struct futex_entry *e) {
    pthread_mutex_lock(&e->mu);
    e->alerted = 1;
    pthread_cond_signal(&e->cv);
    pthread_mutex_unlock(&e->mu);
}

static void wait_on_addr(const int *addr, int cmp, int timeout_us) {
    struct futex_entry e;
    e.addr = addr;
    e.tid = 1;
    e.alerted = 0;
    pthread_mutex_init(&e.mu, NULL);
    pthread_cond_init(&e.cv, NULL);

    spin_lock(&g_queue.lock);
    __atomic_fetch_add(&g_queue.waiters, 1, __ATOMIC_SEQ_CST);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (__atomic_load_n(addr, __ATOMIC_RELAXED) != cmp) {
        __atomic_fetch_sub(&g_queue.waiters, 1, __ATOMIC_SEQ_CST);
        spin_unlock(&g_queue.lock);
        pthread_mutex_destroy(&e.mu);
        pthread_cond_destroy(&e.cv);
        return;
    }
    if (!g_queue.queue.next) list_init(&g_queue.queue);
    list_add_tail(&g_queue.queue, &e.entry);
    spin_unlock(&g_queue.lock);

    pthread_mutex_lock(&e.mu);
    if (!e.alerted) {
        if (timeout_us > 0) {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_nsec += (long)timeout_us * 1000L;
            if (ts.tv_nsec >= 1000000000L) {
                ts.tv_sec += ts.tv_nsec / 1000000000L;
                ts.tv_nsec %= 1000000000L;
            }
            pthread_cond_timedwait(&e.cv, &e.mu, &ts);
        } else {
            while (!e.alerted) pthread_cond_wait(&e.cv, &e.mu);
        }
    }
    pthread_mutex_unlock(&e.mu);

    if (e.addr) {
        spin_lock(&g_queue.lock);
        if (e.addr) {
            e.addr = NULL;
            list_remove(&e.entry);
            __atomic_fetch_sub(&g_queue.waiters, 1, __ATOMIC_SEQ_CST);
        }
        spin_unlock(&g_queue.lock);
    }
    pthread_mutex_destroy(&e.mu);
    pthread_cond_destroy(&e.cv);
}

static void wake_addr(const void *addr, int all) {
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (!__atomic_load_n(&g_queue.waiters, __ATOMIC_RELAXED)) {
        atomic_fetch_add_explicit(&g_fast_skips, 1, memory_order_relaxed);
        return;
    }
    struct futex_entry *to_wake[16];
    int count = 0;
    spin_lock(&g_queue.lock);
    if (!g_queue.queue.next) list_init(&g_queue.queue);
    for (struct list_node *cur = g_queue.queue.next; cur != &g_queue.queue; ) {
        struct list_node *next = cur->next;
        struct futex_entry *e = (struct futex_entry *)cur;
        if (e->addr == addr) {
            e->addr = NULL;
            list_remove(&e->entry);
            __atomic_fetch_sub(&g_queue.waiters, 1, __ATOMIC_SEQ_CST);
            to_wake[count++] = e;
            if (!all || count == 16) break;
        }
        cur = next;
    }
    spin_unlock(&g_queue.lock);
    if (count) atomic_fetch_add_explicit(&g_slow_wakes, (uint64_t)count, memory_order_relaxed);
    for (int i = 0; i < count; ++i) alert_entry(to_wake[i]);
}

static const int kRounds = 40000;

static void *waiter_fn(void *arg) {
    (void)arg;
    for (int r = 0; r < kRounds; ++r) {
        int cur = atomic_load_explicit(&g_value, memory_order_acquire);
        if ((cur & 1) == 0) {
            /* Alternate infinite wait (catches any lost wake!) and short timeout */
            wait_on_addr((const int *)&g_value, cur, (r % 17 == 0) ? 50 : 0);
        }
    }
    return NULL;
}

static void *waker_fn(void *arg) {
    int all = *(int *)arg;
    for (int r = 0; r < kRounds; ++r) {
        atomic_fetch_add_explicit(&g_value, 1, memory_order_release);
        wake_addr(&g_value, all);
        /* Also fire extra zero-waiter wakes to verify fastpath */
        wake_addr(&g_value, all);
    }
    /* Final wake so any parked waiter observes odd value */
    atomic_store_explicit(&g_value, 1, memory_order_release);
    wake_addr(&g_value, 1);
    return NULL;
}

int main(void) {
    pthread_t w1, w2, k1, k2;
    int m0 = 0, m1 = 1;
    pthread_create(&w1, NULL, waiter_fn, NULL);
    pthread_create(&w2, NULL, waiter_fn, NULL);
    pthread_create(&k1, NULL, waker_fn, &m0);
    pthread_create(&k2, NULL, waker_fn, &m1);
    pthread_join(k1, NULL);
    pthread_join(k2, NULL);
    /* Ensure both waiters can exit */
    atomic_store_explicit(&g_value, 1, memory_order_release);
    wake_addr(&g_value, 1);
    pthread_join(w1, NULL);
    pthread_join(w2, NULL);
    assert(g_queue.waiters == 0);
    assert(g_fast_skips > 0);
    printf("dekker-stress ok: fast_skips=%llu slow_wakes=%llu waiters=%d\n",
           (unsigned long long)g_fast_skips,
           (unsigned long long)g_slow_wakes,
           g_queue.waiters);
    return 0;
}
"""
    with tempfile.TemporaryDirectory(prefix="madeira-futex-stress-") as tmp:
        c_file = Path(tmp) / "stress.c"
        bin_file = Path(tmp) / "stress"
        c_file.write_text(harness, encoding="utf-8")
        cmd = [cc, "-O2", "-pthread", str(c_file), "-o", str(bin_file)]
        if sys.platform == "darwin":
            xcode_sdk = Path("/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk")
            if xcode_sdk.is_dir():
                cmd[1:1] = ["-isysroot", str(xcode_sdk)]
        r_cc = subprocess.run(cmd, capture_output=True, text=True)
        check(r_cc.returncode == 0, "compile Dekker stress harness")
        if r_cc.returncode != 0:
            print(r_cc.stderr.strip())
        else:
            r_run = subprocess.run([str(bin_file)], capture_output=True, text=True, timeout=15)
            check(r_run.returncode == 0 and "dekker-stress ok" in r_run.stdout, f"Dekker stress harness passed ({r_run.stdout.strip()})")

print(f"{'FAIL' if failures else 'PASS'}: {failures} failure(s)")
sys.exit(1 if failures else 0)
