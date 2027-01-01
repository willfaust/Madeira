#!/usr/bin/env python3
"""Exercise Reset against the actual async list helpers with a host address wait."""
import pathlib
import subprocess
import tempfile

src = pathlib.Path(__file__).resolve().parents[2] / "madeira-d3d12/src/pe/madeira_d3d12.c"
text = src.read_text()
assert "mad_list_replay_done(j->lists[i]);" in text, "worker must publish replay completion"
worker = text.split("case MAD_SUB_ECL: {", 1)[1]
assert worker.index("mad_list_replay_done(") < worker.index("list_Release(")
assert "mad_list_park(l)" in text, "Reset must check the opt-in wait before polling"


def function(signature):
    start = text.index(signature + " {")
    return text[start:text.index("\n}", start) + 2] + "\n"


code = r"""
#include <assert.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>
#include <stdatomic.h>
typedef int32_t LONG;
typedef unsigned DWORD;
struct mad_list { volatile LONG inflight, reset_waiters; };
#define InterlockedIncrement(p) __atomic_add_fetch(p, 1, __ATOMIC_SEQ_CST)
#define InterlockedDecrement(p) __atomic_sub_fetch(p, 1, __ATOMIC_SEQ_CST)
#define InterlockedCompareExchange(p, a, b) __sync_val_compare_and_swap(p, b, a)
static _Thread_local DWORD last_error;
#define GetLastError() last_error
#define SetLastError(e) (last_error=(e))
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
static atomic_int sleeps, wakes;
static volatile LONG g_reset_parks, g_reset_fallbacks;
static bool fail, early, spurious;
static void wake(void *addr) {
    assert(addr);
    pthread_mutex_lock(&lock);
    ++wakes;
    pthread_cond_broadcast(&cond);
    pthread_mutex_unlock(&lock);
}
static bool park(volatile void *addr, void *expected, size_t size, DWORD ms) {
    assert(size == sizeof(LONG) && ms > 0 && ms < 100);
    last_error = 123;
    ++sleeps;
    if (fail) return false;
    if (early) { __atomic_store_n((volatile LONG *)addr, 0, __ATOMIC_RELEASE); return true; }
    if (spurious) { spurious = false; return true; }
    pthread_mutex_lock(&lock);
    if (__atomic_load_n((volatile LONG *)addr, __ATOMIC_ACQUIRE) == *(LONG *)expected)
        pthread_cond_wait(&cond, &lock);
    pthread_mutex_unlock(&lock);
    return true;
}
static void (*g_reset_wake)(void *);
static bool (*g_reset_wait)(volatile void *, void *, size_t, DWORD);
""" + function("static void mad_list_replay_done(struct mad_list *l)") + function(
    "static void mad_list_park(struct mad_list *l)") + r"""
static void *waiter(void *p) {
    last_error = 42;
    mad_list_park(p);
    assert(last_error == 42);
    assert(!__atomic_load_n(&((struct mad_list *)p)->inflight, __ATOMIC_ACQUIRE));
    return NULL;
}
int main(void) {
    struct mad_list l = {1, 0};
    alarm(8);
    mad_list_park(&l);
    assert(l.inflight == 1 && !l.reset_waiters && !sleeps);
    mad_list_replay_done(&l);
    assert(!l.inflight && !wakes);
    g_reset_wait = park;
    g_reset_wake = wake;
    mad_list_park(&l);
    assert(!sleeps && !l.reset_waiters);
    l.inflight = 1;
    fail = true;
    mad_list_park(&l);
    assert(l.inflight == 1 && !l.reset_waiters && sleeps == 1);
    fail = false;
    early = true;
    waiter(&l);
    assert(!l.reset_waiters && sleeps == 2);
    early = false;
    spurious = true;
    for (int j = 0; j < 200; j++) {
        pthread_t t;
        int before = sleeps, notified = wakes;
        l.inflight = 2;
        assert(!pthread_create(&t, NULL, waiter, &l));
        while (sleeps == before) sched_yield();
        mad_list_replay_done(&l);
        assert(__atomic_load_n(&l.inflight, __ATOMIC_ACQUIRE) == 1 && wakes == notified);
        mad_list_replay_done(&l);
        assert(!pthread_join(t, NULL));
        assert(!l.inflight && !l.reset_waiters && wakes <= notified + 1);
    }
    assert(g_reset_fallbacks == 1 && g_reset_parks == sleeps && wakes > 0);
    puts("PASS: disabled, idle, fallback, early completion, spurious wake and 200 repeated submissions");
}
"""
with tempfile.TemporaryDirectory() as tmp:
    exe = pathlib.Path(tmp) / "reset-wait"
    subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-pthread",
                    "-x", "c", "-", "-o", str(exe)], input=code, text=True, check=True)
    subprocess.run([str(exe)], check=True, timeout=12)
