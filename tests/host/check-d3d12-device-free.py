#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""d3d12-device-free (madeira-d3d12/src/pe/madeira_d3d12.c): the changed code cut out of the source and run on this host under
ASan/UBSan with stand-ins for Metal and Windows, switch on and off. No GPU, no Wine."""
from pathlib import Path
import re, subprocess, sys, tempfile
src = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8')
bad = 0
def check(what, ok):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what); bad += not ok
def func(name):
    m = re.findall(r'^static [^\n;]*\b%s\([^;{]*\) \{\n.*?^\}\n' % name, src, re.S | re.M)
    assert len(m) == 1, name
    return m[0]
def run(code, env=''):
    with tempfile.TemporaryDirectory() as t:
        c = Path(t) / 't.c'; c.write_text(code)
        p = subprocess.run(['clang', '-g', '-w', '-fsanitize=address,undefined', '-fno-sanitize-recover=all', '-o', t + '/t', str(c), '-lm'], capture_output=True, text=True)
        if p.returncode: print(p.stderr[:3000]); return None
        r = subprocess.run([t + '/t', env], capture_output=True, text=True, timeout=60)
        if r.returncode: print(r.stdout[-1000:], r.stderr[-3000:]); return None
        return r.stdout.split()
PRE = '''#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
typedef unsigned UINT, DWORD; typedef uint64_t UINT64; typedef int32_t LONG; typedef int64_t LONG64; typedef uint8_t UINT8; typedef uint16_t UINT16; typedef int HRESULT; typedef int BOOL; typedef uint64_t obj_handle_t;
#define STDMETHODCALLTYPE
#define WINAPI
#define S_OK 0
#define E_FAIL (-1)
#define E_INVALIDARG (-2)
#define E_OUTOFMEMORY (-3)
#define E_NOTIMPL (-4)
#define InterlockedIncrement(p) __sync_add_and_fetch(p, 1)
#define InterlockedDecrement(p) __sync_sub_and_fetch(p, 1)
#define InterlockedExchangeAdd(p, v) __sync_fetch_and_add(p, v)
#define d3d12_log(...) ((void)0)
static const char *g_env = "";
static DWORD GetEnvironmentVariableA(const char *k, char *v, DWORD n) { size_t l = strlen(g_env); (void)k; if (!l) return 0; strcpy(v, g_env); return (DWORD)l; }
'''

rel = func('device_Release')
check('asked once, before the lists are freed and after both workers stopped', rel.count('mad_device_free_rest(d)') == 1 and
      rel.index('d->retire_thread = NULL') < rel.index('mad_device_free_rest(d)') < rel.index('free(d->mhret)') < rel.index('free(d->ring_pool)'))
check('the queue and the device go after it', rel.index('mad_device_free_rest(d)') < rel.index('NSObject_release(d->mtl_queue)'))
code = PRE + r"""
#define EnterCriticalSection(p) ((void)0)
#define LeaveCriticalSection(p) ((void)0)
#define MEM_RELEASE 1
struct mad_ringchunk { obj_handle_t buf; };
struct mad_device { const char *name; int heap_lock; struct mad_mhret { obj_handle_t heap; UINT64 serial; void *mem; } *mhret; unsigned nmhret; struct mad_ringchunk *ring_pool, *ring_retired; unsigned nring_pool, nring_retired; obj_handle_t null_buffer, enc_fence, resset; };
static volatile LONG g_ring_chunks; static int rel[1000], freed, inset[1000];
static void NSObject_release(obj_handle_t o) { assert(o < 1000); assert(!rel[o]++); }
static void VirtualFree(void *p, int a, int b) { free(p); freed++; }
static UINT64 mad_gpu_completed(struct mad_device *d) { return 0; }
static void mad_unresident(struct mad_device *d, obj_handle_t h) { assert(d->resset && !rel[d->resset]); inset[h] = 1; }
""" + func('mad_mheap_reclaim') + func('mad_device_free_on') + func('mad_device_free_rest') + r"""
int main(int c, char **v) {
    int on, k, heaps = 0; struct mad_device d = { "t" }; g_env = v[1]; on = strcmp(v[1], "1") == 0;
    d.mhret = calloc(200, sizeof *d.mhret); d.nmhret = 200;
    for (k = 0; k < 200; k++) { if (k & 1) d.mhret[k].heap = 1 + k; else d.mhret[k].mem = malloc(16); }
    d.ring_pool = calloc(5, sizeof *d.ring_pool); d.ring_retired = calloc(3, sizeof *d.ring_retired); d.nring_pool = 5; d.nring_retired = 3; g_ring_chunks = 9;
    for (k = 0; k < 5; k++) d.ring_pool[k].buf = 300 + k; for (k = 0; k < 3; k++) d.ring_retired[k].buf = 310 + k;
    d.null_buffer = 400; d.enc_fence = 401; d.resset = 402;
    mad_mheap_reclaim(&d, 1); mad_device_free_rest(&d);
    for (k = 0; k < 201; k++) heaps += rel[k];
    if (on) { assert(heaps == 100 && freed == 100 && g_ring_chunks == 1 && rel[300] && rel[304] && rel[312] && rel[400] && rel[401] && rel[402]); }
    else { assert(heaps + freed == 64 && g_ring_chunks == 9 && !rel[300] && !rel[402]); for (k = 0; k < (int)d.nmhret; k++) free(d.mhret[k].mem); }
    free(d.mhret); free(d.ring_pool); free(d.ring_retired);
    puts("ok"); return 0;
}
"""
for env, what in (('1', '1: 200 waiting heaps, the ring chunks and the residency set all go, each once'), ('', 'unset: 64 go, the rest stays, as before'), ('0', '0: the same')):
    check(what, run(code, env) == ['ok'])
sys.exit(bool(bad))
