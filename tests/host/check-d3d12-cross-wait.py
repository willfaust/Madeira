#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Follows a check by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), rewritten for Madeira on 2026-12-24.
"""env.MADEIRA_D3D12_CROSS_WAIT: a queue that waited for another queue and signals without a batch of
its own does not report done before the awaited batch ends.

Runs queue_Wait, mad_signal_async, mad_fence_worker's order and the new helpers, cut out of
madeira_d3d12.c, against a fake GPU. A run without the fix fails the "Signal not queued yet" cases.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
s = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head, must=1):
    if not must and s.count(head) != 1: return ''
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def has(field): return field in s
note = func('static void mad_queue_note_wait(struct mad_queue *q, struct mad_fence *f, UINT64 value) {', 0)
sub = s[s.index('        case MAD_SUB_WAIT:\n'):]; sub = sub[:sub.index('break;')]
code = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#define STDMETHODCALLTYPE
#define FALSE 0
#define S_OK 0
#define E_INVALIDARG -2
#define MAD_SUB_WAIT 3
#define d3d12_log(...) (n_log++)
typedef int HRESULT; typedef long LONG; typedef int64_t LONG64; typedef uint64_t UINT64; typedef unsigned DWORD, UINT; typedef void *HANDLE; typedef uint64_t obj_handle_t;
typedef struct { int x; } CRITICAL_SECTION; typedef struct { int x; } ID3D12CommandQueue; typedef struct { int x; } ID3D12Fence;
static int n_log;
#define EnterCriticalSection(x) ((void)0)
#define LeaveCriticalSection(x) ((void)0)
#define InterlockedIncrement(p) __atomic_add_fetch(p, 1, __ATOMIC_SEQ_CST)
static LONG64 InterlockedCompareExchange64(volatile LONG64 *p, LONG64 v, LONG64 c) { __atomic_compare_exchange_n(p, &c, v, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); return c; }
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
#define Sleep(x) ((void)0)
#define SetEvent(x) ((void)0)
#define CreateEventW(...) ((HANDLE)1)
#define CreateThread(...) ((HANDLE)1)
#define mad_fence_worker 0
#define ID3D12Fence_AddRef(f) ((void)0)
#define ID3D12Fence_Release(f) ((void)0)
#define mad_sync_diag_load() ((void)0)
#define mad_qtrace(...) ((void)0)
#define mad_sub_enqueue(q, j) ((void)0)
static int g_sk_n, g_fence_strict, g_sd_state, g_qtrace, g_vt_on; static LONG g_vt_qw, g_vt_qw_fast, g_vt_qw_early, g_sd_strict_waits, g_perf_qwait_sleeps;
struct mad_subjob { int kind; ID3D12Fence *fence; UINT64 value; };
struct mad_fence_job { UINT64 serial; ID3D12Fence *fence; UINT64 value; obj_handle_t cbs[16]; unsigned ncbs; };
struct mad_device { int gpu_event, ncap; CRITICAL_SECTION fence_lock; HANDLE fence_wake, fence_thread; DWORD fence_tid; struct mad_fence_job *fence_jobs; unsigned nfence_jobs, fence_jobs_cap; volatile LONG64 gpu_serial_committed; };
struct mad_queue { struct mad_device *device; CRITICAL_SECTION submit_lock; UINT64 last_serial, batches; volatile LONG64 wait_serial; HANDLE sub_thread; obj_handle_t pending[16]; unsigned npending; };
struct mad_fence { CRITICAL_SECTION lock; UINT64 value; volatile LONG64 submitted, committed, committed_serial; struct mad_queue *volatile sig_q; volatile LONG64 sig_value, sig_batch; };
static int mad_grow(void **p, unsigned *cap, unsigned n, size_t z) { if (n > *cap) { *p = realloc(*p, n * z); *cap = n; } return 1; }
/* An open batch of queue A, committed by whoever flushes first. */
static struct mad_queue *open_q; static UINT64 open_serial;
static void flush(struct mad_device *d) { if (open_q) { open_q->last_serial = open_serial; d->gpu_serial_committed = open_serial; open_q = 0; } }
#define mad_device_flush_all(d) flush(d)
static void mad_wait_committed(struct mad_fence *f, UINT64 v) { (void)f; (void)v; }
''' + ''.join(func(h, 0) for h in ('static int mad_cross_wait_on(void) {', 'static void mad_serial_raise(volatile LONG64 *p, UINT64 serial) {')) + note \
  + func('static int mad_signal_async(struct mad_queue *q, ID3D12Fence *fence, UINT64 value) {') \
  + func('static HRESULT STDMETHODCALLTYPE queue_Wait(ID3D12CommandQueue *This, ID3D12Fence *fence, UINT64 value) {') + r'''
static void sub_wait(struct mad_queue *q, struct mad_subjob *j) { switch (j->kind) { ''' + sub + r''' break; } }
static void publish(struct mad_fence *f, UINT64 v) { if ((UINT64)f->committed < v) f->committed = v; }   /* mad_fence_committed */
/* The worker takes the jobs in order; the GPU has reached `gpu`. Returns 1 when `f` got `v` before batch `need` ended. */
static int early(struct mad_device *d, struct mad_fence *f, UINT64 v, UINT64 need) {
    UINT64 gpu; unsigned k;
    for (gpu = 0, k = 0; k < d->nfence_jobs; k++) {
        if (d->fence_jobs[k].serial > gpu) gpu = d->fence_jobs[k].serial;   /* waits for that batch */
        if ((struct mad_fence *)d->fence_jobs[k].fence == f && d->fence_jobs[k].value == v) return gpu < need;
    }
    return -1;
}
#define Q(x) ((ID3D12CommandQueue *)&x)
#define F(x) ((ID3D12Fence *)&x)
int main(void) {
    int mode;
    /* 0: the awaited Signal is queued already. 1: only asked for, its batch committed. 2: only asked for, its batch still open.
     * 3: as 1, seen by the submission worker. 4: as 1, and queue C waits for B in turn. */
    for (mode = 0; mode < 5; mode++) {
        struct mad_device d = { .gpu_event = 1, .gpu_serial_committed = 90 };
        struct mad_queue a = { .device = &d, .last_serial = 90 }, b = { .device = &d, .last_serial = 40 }, c = { .device = &d };
        struct mad_fence f1 = { 0 }, f2 = { 0 }, f3 = { 0 };
        int r;
        open_q = &a; open_serial = 100;
        if (mode != 2) flush(&d);
        f1.submitted = 5;                                             /* A: Signal(f1, 5) asked for ... */
        if (mode == 0) { mad_signal_async(&a, F(f1), 5); publish(&f1, 5); }
        if (mode == 3) { struct mad_subjob j = { MAD_SUB_WAIT, F(f1), 5 }; sub_wait(&b, &j); } else queue_Wait(Q(b), F(f1), 5);
        f2.submitted = 7; mad_signal_async(&b, F(f2), 7); publish(&f2, 7);   /* B: Wait, then Signal(f2, 7) */
        if (mode == 4) { queue_Wait(Q(c), F(f2), 7); f3.submitted = 1; d.nfence_jobs = 0; mad_signal_async(&c, F(f3), 1); r = early(&d, &f3, 1, 100); }
        else r = early(&d, &f2, 7, 100);
        if (mode) { mad_signal_async(&a, F(f1), 5); publish(&f1, 5); }       /* ... and queued only now */
        printf("%s ", r < 0 ? "lost" : r ? "early" : "ok");
    }
    {   /* a wait that is over, and a queue with newer work of its own: nothing changes */
        struct mad_device d = { .gpu_event = 1, .gpu_serial_committed = 200 };
        struct mad_queue b = { .device = &d, .last_serial = 40 }, e = { .device = &d, .last_serial = 150 };
        struct mad_fence f1 = { .value = 5, .submitted = 5, .committed = 5, .committed_serial = 100 }, f2 = { 0 }, f4 = { .submitted = 5, .committed = 5, .committed_serial = 100 };
        queue_Wait(Q(b), F(f1), 5); mad_signal_async(&b, F(f2), 7);
        queue_Wait(Q(e), F(f4), 5); mad_signal_async(&e, F(f2), 8);
        printf("%s %s", d.fence_jobs[0].serial == 40 ? "same" : "changed", d.fence_jobs[1].serial == 150 ? "same" : "changed");
    }
    printf(" log=%d\n", n_log);
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, want, what in ((None, r'ok ok ok ok ok same same log=[1-3]', 'on: B reports done only after the batch it waited for, also when the Signal was not queued yet; finished waits and newer own work change nothing; at most 3 log lines'),
                              ('0', r'ok early early early early same same log=1', '0: as before (wrong only while the awaited Signal is not queued yet)')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D12_CROSS_WAIT'}
        if value: env['MADEIRA_D3D12_CROSS_WAIT'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
        ok = re.fullmatch(want, got) is not None; bad += not ok
        print(('PASS: ' if ok else f'FAIL (got {got}): ') + what)
sys.exit(bool(bad))
