#!/usr/bin/env python3
"""msc-crash-retry (madeira.cfg, default on): a crash inside Apple's shader converter; no Metal.

Resident Evil Requiem (0.3.17, 2026-12-26 12:55 PM MT): the converter crashed on one pixel shader, the request still
said OK with 0 bytes, the game got E_FAIL and stopped, and the empty library was stored in the shader cache.
Cuts the helpers out of madeira_d3d12.c, compiles them with pthreads behind the Windows calls and a scripted converter:
  - no crash: one call, on the caller's own thread, with a private copy of the bytecode;
  - one crash: a second call on another thread while no other conversion runs, and its result is returned; that caller's
    later shaders go to new threads, other threads keep converting in place;
  - two crashes: MADEIRA_IR_NO_METALLIB with 0 bytes, and the same shader is not converted again in this session;
  - loader lock held: no thread is made, the second try runs in place;
  - msc-crash-retry = 0: one plain call and the old answer.
And textually: no unguarded MadeiraIRConvert, 0 bytes neither stored nor accepted, the placeholder after a give-up.
"""
from pathlib import Path
import subprocess, tempfile

root = Path(__file__).resolve().parents[2]
pe = (root / "madeira-d3d12/src/pe/madeira_d3d12.c").read_text()


def cut(a, b):
    i = pe.index(a)
    return pe[i:pe.index(b, i)]


conf = cut("/* msc-crash-retry and msc-serial: see mad_ir_convert_guarded. */", "/* Fills every output as MadeiraIRConvert would")
guard = cut("#define MAD_IR_STARTED ", "/* A sizing call that misses: convert ONCE, with room")
impl = cut("static void mad_ir_convert_cached_impl(struct madeira_ir_convert_args *a) {", "/* SHARED METAL LIBRARIES.")
full = cut("static int mad_sc_convert_full(", "/* madeira-bcd msc-fail-memo")
apply_ = cut("static int mad_sc_apply(", "    q = blob + sizeof h;")
load = cut("static int mad_sc_load(", "\n}\n")
assert "MadeiraIRConvert(" not in impl and "MadeiraIRConvert(" not in full, "every conversion is guarded"
assert pe.count("MadeiraIRConvert(") - guard.count("MadeiraIRConvert(") == sum(
    l.count("MadeiraIRConvert(") for l in pe.splitlines() if l.lstrip().startswith(("*", "/*"))), "no other call"
assert "->ret_len || !mad_ir_crash_retry_on()) && mad_sc_apply(" in load, "a stored empty library is not accepted"
assert "mad_ir_crash_retry_on" not in apply_, "the stage memo's entries, which have no library bytes, are accepted"
assert "(a->ret_len || !mad_ir_crash_retry_on())" in impl and "if (!b.ret_len ||" in full, "an empty library is not stored"
assert "if (mad_pso_placeholder_on() || g_ir_giveups)" in pe, "placeholder after a give-up"
print("ok   every conversion is guarded; empty libraries are neither stored nor accepted")

harness = r'''
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "madeira_ir_abi.h"
typedef uint64_t UINT64; typedef uint32_t UINT32; typedef int LONG; typedef size_t SIZE_T; typedef unsigned DWORD; typedef void *HANDLE;
typedef unsigned char BOOLEAN; typedef int RTL_CRITICAL_SECTION;
#define WINAPI
#define INFINITE 0xffffffffu
#define TLS_OUT_OF_INDEXES 0xffffffffu
typedef pthread_rwlock_t SRWLOCK;
#define SRWLOCK_INIT PTHREAD_RWLOCK_WRITER_NONRECURSIVE_INITIALIZER_NP   /* a waiting writer goes first, as in Wine */
#define AcquireSRWLockShared pthread_rwlock_rdlock
#define ReleaseSRWLockShared pthread_rwlock_unlock
#define AcquireSRWLockExclusive pthread_rwlock_wrlock
#define ReleaseSRWLockExclusive pthread_rwlock_unlock
#define InterlockedIncrement(p) __sync_add_and_fetch(p, 1)
#define InterlockedCompareExchange(p, v, c) __sync_val_compare_and_swap(p, c, v)
static DWORD TlsAlloc(void) { pthread_key_t k; return pthread_key_create(&k, NULL) ? TLS_OUT_OF_INDEXES : (DWORD)k; }
static void TlsFree(DWORD k) { pthread_key_delete(k); }
static void TlsSetValue(DWORD k, void *v) { pthread_setspecific(k, v); }
static void *TlsGetValue(DWORD k) { return pthread_getspecific(k); }
static int threads;
struct st { DWORD (*f)(void *); void *a; };
static void *run(void *p) { struct st s = *(struct st *)p; free(p); s.f(s.a); return NULL; }
static HANDLE CreateThread(void *x, SIZE_T n, DWORD (*f)(void *), void *a, DWORD fl, void *id) {
    pthread_t t; struct st *s = malloc(sizeof *s); s->f = f; s->a = a; __sync_add_and_fetch(&threads, 1);
    pthread_create(&t, NULL, run, s); return (HANDLE)t;
}
static void WaitForSingleObject(HANDLE h, DWORD ms) { pthread_join((pthread_t)h, NULL); }
static void CloseHandle(HANDLE h) {}
static int lock_word, locked; static char peb[0x200], teb[0x100];
static BOOLEAN held(RTL_CRITICAL_SECTION *l) { return l == &lock_word && locked; }
static void *GetModuleHandleA(const char *n) { return peb; }
static void *GetProcAddress(void *m, const char *n) { return strcmp(n, "RtlIsCriticalSectionLockedByThread") ? NULL : (void *)held; }
static void *NtCurrentTeb(void) { return teb; }
static void d3d12_log(const char *f, ...) {}
static long long cfg = 1;
static long long mad_cfg_int_pe(const char *k, long long d) { return strcmp(k, "msc-crash-retry") ? d : cfg; }
/* the scripted converter: byte 20 of the bytecode = how many calls for this shader crash */
static int calls, busy, seen[256]; static uint64_t last_dxil; static pthread_t last_thread; static int overlap_on_retry;
static void MadeiraIRConvert(struct madeira_ir_convert_args *a) {
    const unsigned char *b = (const unsigned char *)(uintptr_t)a->dxil; int n;
    int others = __sync_fetch_and_add(&busy, 1);
    __sync_add_and_fetch(&calls, 1); n = __sync_add_and_fetch(&seen[b[4]], 1);
    if (n > 1 && b[20] && others) overlap_on_retry = 1;
    last_dxil = a->dxil; last_thread = pthread_self();
    for (volatile int i = 0; i < 20000; i++) ;
    if (n > b[20]) { a->ret_len = 100 + b[4]; a->ret_status = MADEIRA_IR_OK; }
    __sync_sub_and_fetch(&busy, 1);
}
''' + conf + guard + r'''
#define EXPECT(c, w) do { if (!(c)) { printf("FAIL %s\n", w); return 1; } printf("ok   %s\n", w); } while (0)
static unsigned char sh[256][32];
static struct madeira_ir_convert_args conv(int id, int crashes) {
    struct madeira_ir_convert_args a; memset(&a, 0, sizeof a);
    sh[id][4] = id; sh[id][20] = crashes; a.dxil = (uint64_t)(uintptr_t)sh[id]; a.dxil_len = 32;
    mad_ir_convert_guarded(&a); return a;
}
static volatile int stop;
static void *noise(void *p) { int id = (int)(intptr_t)p; while (!stop) { struct madeira_ir_convert_args a = conv(id, 0); if (a.ret_len != 100 + id) abort(); } return NULL; }
int main(int argc, char **argv) {
    struct madeira_ir_convert_args a; pthread_t t[4]; int c, i;
    *(void **)(teb + 0x60) = peb; *(void **)(peb + 0x110) = &lock_word;
    if (argc > 1) {
        cfg = 0; a = conv(1, 1);
        EXPECT(calls == 1 && a.ret_status == MADEIRA_IR_OK && !a.ret_len && last_dxil == (uint64_t)(uintptr_t)sh[1] && !threads, "off: one plain call, the old empty answer");
        return 0;
    }
    a = conv(1, 0);
    EXPECT(calls == 1 && a.ret_status == MADEIRA_IR_OK && a.ret_len == 101 && !threads && pthread_equal(last_thread, pthread_self()), "no crash: one call on the caller's thread");
    EXPECT(last_dxil != (uint64_t)(uintptr_t)sh[1] && a.dxil == (uint64_t)(uintptr_t)sh[1], "the converter reads a private copy, the request keeps the game's pointer");
    for (i = 0; i < 4; i++) pthread_create(&t[i], NULL, noise, (void *)(intptr_t)(200 + i));
    a = conv(2, 1);
    EXPECT(seen[2] == 2 && a.ret_status == MADEIRA_IR_OK && a.ret_len == 102 && threads == 1, "one crash: the second try's library is returned, from a new thread");
    EXPECT(!overlap_on_retry, "the second try runs with no other conversion");
    a = conv(3, 0);
    EXPECT(seen[3] == 1 && a.ret_len == 103 && threads == 2, "the thread it crashed on does not call the converter again");
    a = conv(4, 9);
    EXPECT(seen[4] == 2 && a.ret_status == MADEIRA_IR_NO_METALLIB && !a.ret_len && g_ir_giveups == 1, "two crashes: a failure, not an empty library");
    a = conv(4, 9);
    EXPECT(seen[4] == 2 && a.ret_status == MADEIRA_IR_NO_METALLIB, "the same shader is not converted again in this session");
    stop = 1; for (i = 0; i < 4; i++) pthread_join(t[i], NULL);
    EXPECT(threads == 4, "other threads kept converting in place");
    c = threads; locked = 1; a = conv(5, 1);
    EXPECT(seen[5] == 2 && a.ret_len == 105 && threads == c, "loader lock held: no thread is made");
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    c, exe = Path(d, "t.c"), Path(d, "t")
    c.write_text(harness)
    subprocess.run(["cc", "-O1", "-w", "-pthread", "-I", str(root / "madeira-d3d12/src"), str(c), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=60)
    subprocess.run([str(exe), "off"], check=True, timeout=60)
print("PASS")
