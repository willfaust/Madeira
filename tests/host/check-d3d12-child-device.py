#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_D3D12_CHILD_DEVICE: GetDevice of a fence, allocator, pipeline and root signature answers their own device.

Runs the four GetDevice functions of madeira_d3d12.c after a second device was made (and once more after it was destroyed).
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
s = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head, must=1):
    if not must and s.count(head) != 1: return ''
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
new = 'static struct mad_device *g_live_dev;' in s
K = ('alloc', 'fence', 'pso', 'rootsig')
code = r'''
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDMETHODCALLTYPE
#define E_POINTER -1
#define E_FAIL -2
#define d3d12_log(...) ((void)0)
#define SRWLOCK pthread_rwlock_t
#define SRWLOCK_INIT PTHREAD_RWLOCK_INITIALIZER
#define AcquireSRWLockExclusive pthread_rwlock_wrlock
#define ReleaseSRWLockExclusive pthread_rwlock_unlock
#define AcquireSRWLockShared pthread_rwlock_rdlock
#define ReleaseSRWLockShared pthread_rwlock_unlock
#define InterlockedDecrement(p) __sync_sub_and_fetch(p, 1)
#define InterlockedCompareExchange(p, n, o) __sync_val_compare_and_swap(p, o, n)
typedef int HRESULT, LONG, REFIID; typedef unsigned DWORD, ULONG;
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
typedef struct { int x; } ID3D12Device10, ID3D12Device, ID3D12CommandAllocator, ID3D12Fence, ID3D12PipelineState, ID3D12RootSignature;
struct vt { HRESULT (*QueryInterface)(ID3D12Device10 *, REFIID, void **); };
struct mad_device { struct vt *vtbl; LONG refs; struct mad_device *live_next; int dead; };
struct mad_alloc { struct mad_device *owner; }; struct mad_fence { struct mad_device *owner; }; struct mad_pso { struct mad_device *owner; }; struct mad_rootsig { struct mad_device *owner; };
static struct mad_device *g_last_device;
static HRESULT qi(ID3D12Device10 *T, REFIID r, void **o) { struct mad_device *d = (void *)T; if (d->dead) { puts("reads a destroyed device"); exit(0); } d->refs++; *o = d; return 0; }
static ULONG device_Release(ID3D12Device *T) { return InterlockedDecrement(&((struct mad_device *)T)->refs); }
''' + (s[s.index('static SRWLOCK g_live_dev_lock'):s.index('/* ---- fence ------')] if new else '#define mad_dev_live(d, a) ((void)0)\n') \
 + func('static HRESULT mad_child_get_device(') + func('static HRESULT mad_owned_get_device(', 0) \
 + ''.join(func(f'static HRESULT STDMETHODCALLTYPE {k}_GetDevice(') for k in K) + r'''
static struct vt VT = { qi };
static struct mad_device *mk(void) { struct mad_device *d = calloc(1, sizeof *d); d->vtbl = &VT; d->refs = 1; g_last_device = d; mad_dev_live(d, 1); return d; }
static void ask(struct mad_device *a) {
    struct mad_device *o = a; void *r[4] = { 0 }; int i, ok = 0;
''' + ''.join(f'    {k}_GetDevice((void *)&o, 0, &r[{i}]);\n' for i, k in enumerate(K)) + r'''
    for (i = 0; i < 4; i++) { ok += r[i] == a; if (r[i]) device_Release(r[i]); }
    printf("%d of 4, ", ok); fflush(stdout);
}
int main(void) {
    struct mad_device *a = mk(), *b = mk();
    ask(a);
    b->refs = 0; mad_dev_live(b, 0); b->dead = 1;      /* what device_Release does at 0 */
    ask(a); printf("refs %d\n", a->refs);
    return 0;
}
'''
bad = 0
assert not new or (s.count('mad_dev_live(d, 0);') == 1 and s.count('mad_dev_live(d, 1);') == 1 and s.count('->owner = (struct mad_device *)This;') >= 3)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, want, what in ((None, '4 of 4, 4 of 4, refs 1', 'unset: their own device, with a second one alive and after it is gone'),
                              ('0', '0 of 4, reads a destroyed device', '0: the newest device, as before')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D12_CHILD_DEVICE'}
        if value: env['MADEIRA_D3D12_CHILD_DEVICE'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
sys.exit(bool(bad))
