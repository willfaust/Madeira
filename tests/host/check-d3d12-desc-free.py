#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_D3D12_DESC_FREE: descriptor heaps and static-sampler tables give their Metal buffers back.

Cuts device_CreateDescriptorHeap, heap_Release, rootsig_Release, mad_mheap_reclaim and the static-sampler block of
CreateRootSignature out of madeira_d3d12.c, makes and releases 300 of each and counts what Metal still holds.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
s = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head, must=1):
    if not must and s.count(head) != 1: return ''
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(a, b):
    i = s.index(a); return s[i:s.index(b, i)]
rs_rel = func('static ULONG STDMETHODCALLTYPE rootsig_Release(', 0) if '\nstatic ULONG STDMETHODCALLTYPE rootsig_Release(ID3D12RootSignature *T) {\n' in s \
    else between('static ULONG STDMETHODCALLTYPE rootsig_Release(', '\n') + '\n'
block = between('    if (nsampler) {   /* ml923', '\n    for (UINT32 i = 0; i < nparam; i++) {')
code = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDMETHODCALLTYPE
#define WMTResourceStorageModeShared 0
#define S_OK 0
#define E_INVALIDARG -1
#define E_NOTIMPL -2
#define E_OUTOFMEMORY -3
#define MEM_RELEASE 0
typedef int HRESULT, LONG, REFIID; typedef unsigned UINT, DWORD, ULONG, UINT32; typedef unsigned long long UINT64, SIZE_T, obj_handle_t;
typedef struct { int x; } IID; typedef struct { int x; } ID3D12Device, ID3D12DescriptorHeap, ID3D12RootSignature;
typedef struct { int x; } ID3D12DescriptorHeapVtbl, ID3D12RootSignatureVtbl;
typedef enum { D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER, D3D12_DESCRIPTOR_HEAP_TYPE_RTV, D3D12_DESCRIPTOR_HEAP_TYPE_DSV } D3D12_DESCRIPTOR_HEAP_TYPE;
#define D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE 1
typedef struct { D3D12_DESCRIPTOR_HEAP_TYPE Type; UINT NumDescriptors, Flags, NodeMask; } D3D12_DESCRIPTOR_HEAP_DESC;
static ID3D12DescriptorHeapVtbl g_heap_vtbl; static IID IID_ID3D12DescriptorHeap;
#define d3d12_log(...) ((void)0)
#define mad_gc_heap_add(h) ((void)0)
#define mad_gc_heap_remove(h) ((void)0)
#define WMTMarkDirty(p, n) ((void)0)
#define EnterCriticalSection(x) ((void)0)
#define LeaveCriticalSection(x) ((void)0)
#define InterlockedIncrement(p) __sync_add_and_fetch(p, 1)
#define InterlockedDecrement(p) __sync_sub_and_fetch(p, 1)
#define VirtualFree(a, b, c) free(a)
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
struct mad_descriptor { UINT64 gpu_va, texture_view_id, metadata; };
struct mad_rtv { void *r; };
struct WMTBufferInfo { UINT64 length; int options; struct { void *ptr; } memory; UINT64 gpu_address; };
struct WMTSamplerInfo { UINT v[10]; UINT64 gpu_resource_id; };
struct madeira_ir_static_sampler { UINT filter, address_u, address_v, address_w; float mip_lod_bias; UINT max_anisotropy, comparison, border_color; float min_lod, max_lod; UINT shader_register, register_space, visibility; };
struct mad_device { LONG refs; obj_handle_t mtl_device; UINT64 gpu_serial, done;
    ''' + between('struct mad_mhret {', '   /* ml1148').split(';   /*')[0].rstrip() + r'''
    int heap_lock; obj_handle_t *samplers; unsigned nsamplers; };
struct mad_obj { void *vtbl; LONG refs; };
''' + 'struct mad_rootsig { void *vtbl; LONG refs; struct madeira_ir_static_sampler samplers[32]; obj_handle_t stab; UINT64 stab_gpu; const struct mad_descriptor *stab_cpu; struct mad_device *stab_dev; };\n' \
 + func('struct mad_heap {').replace('\n}\n', '\n};\n') + r'''
static LONG g_sd_state, g_desc_guard;
/* Metal: 1 = alive; early counts a buffer released while the GPU could still read it */
static struct { char live, member; UINT64 last_use; } B[4096]; static int nb, nsmp, live, members, early; static struct mad_device *D;
static obj_handle_t MTLDevice_newBuffer(obj_handle_t d, struct WMTBufferInfo *b) { b->memory.ptr = calloc(1, b->length); b->gpu_address = 0x1000 * ++nb; B[nb].live = 1; live++; B[nb].last_use = D->gpu_serial; return nb; }
static void NSObject_release(obj_handle_t o) { if (B[o].last_use > D->done) early++; if (!B[o].live) early += 1000; B[o].live = 0; live--; }
static void mad_resident(struct mad_device *d, obj_handle_t o) { B[o].member = 1; members++; }
static void mad_unresident(struct mad_device *d, obj_handle_t o) { if (!B[o].member) early += 100; B[o].member = 0; members--; }
static obj_handle_t MTLDevice_newSamplerState(obj_handle_t d, struct WMTSamplerInfo *si) { si->gpu_resource_id = 0x900000 + ++nsmp; return nsmp; }
static UINT64 mad_gpu_completed(struct mad_device *d) { return d->done; }
static int mad_grow(void **p, unsigned *cap, unsigned n, size_t z) { if (n > *cap) *p = realloc(*p, (*cap = n * 2) * z); return 1; }
static void mad_dev_ref(struct mad_device *d, int *held) { d->refs++; *held = 1; }
static ULONG device_Release(ID3D12Device *d) { return --((struct mad_device *)d)->refs; }
static int mad_note_sampler(struct mad_device *d, obj_handle_t s) { return 1; }
static void mad_smpdesc_put(UINT64 a, ...) { }
static void mad_sampler_info(struct WMTSamplerInfo *si, UINT f, UINT u, UINT v, UINT w, UINT an, UINT c, UINT b, float l, float m, const char *who) { memset(si, 0, sizeof *si); si->v[0] = f; si->v[1] = u; }
static struct { struct WMTSamplerInfo si; obj_handle_t s; } C[64]; static int nc;
static int mad_smp_cache_get(struct mad_device *d, struct WMTSamplerInfo *si, obj_handle_t *out) { for (int i = 0; i < nc; i++) if (!memcmp(C[i].si.v, si->v, sizeof si->v)) { si->gpu_resource_id = C[i].si.gpu_resource_id; *out = C[i].s; return 1; } return 0; }
static void mad_smp_cache_put(struct mad_device *d, const struct WMTSamplerInfo *si, obj_handle_t s) { C[nc].si = *si; C[nc++].s = s; }
static void mad_pd_purge(const void *o) { } static void mad_uw_overwrite(uintptr_t a, UINT n) { } static void mad_sync_diag_load(void) { g_sd_state = 0; } static void mad_dg_register(void *h) { }
static HRESULT mad_creation_failure(struct mad_device *d, const char *w) { return E_OUTOFMEMORY; }
static HRESULT heap_QI(ID3D12DescriptorHeap *h, REFIID r, void **o);
static ULONG mad_release(struct mad_obj *o) { LONG r = InterlockedDecrement(&o->refs); if (!r) free(o); return r; }
''' + func('static void mad_mheap_reclaim(struct mad_device *d, int all) {') + func('static int mad_desc_free_on(void) {', 0) + func('static void mad_buf_retire(', 0) \
 + rs_rel + func('static ULONG STDMETHODCALLTYPE heap_Release(ID3D12DescriptorHeap *T) {') \
 + 'static HRESULT heap_QI(ID3D12DescriptorHeap *h, REFIID r, void **o) { ((struct mad_heap *)h)->refs++; *o = h; return S_OK; }\n' \
 + func('static HRESULT STDMETHODCALLTYPE device_CreateDescriptorHeap(ID3D12Device *This,') + r'''
static struct mad_rootsig *make_rs(void *This, UINT nsampler) {
    struct mad_rootsig *r = calloc(1, sizeof *r); r->refs = 1;
    for (UINT i = 0; i < nsampler; i++) { r->samplers[i].filter = 0x15; r->samplers[i].address_u = i; r->samplers[i].shader_register = i; }
''' + block + r'''
    return r;
}
int main(void) {
    struct mad_device d = { 1, 1 }; int i, k, bad = 0; D = &d;
    for (i = 0; i < 300; i++) {
        D3D12_DESCRIPTOR_HEAP_DESC hd = { D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 1000, 1 }; void *h; struct mad_rootsig *r;
        device_CreateDescriptorHeap((ID3D12Device *)&d, &hd, 0, &h); r = make_rs(&d, 3);
        for (k = 0; k < 3; k++) if (!r->stab_cpu[k].gpu_va || (k && r->stab_cpu[k].gpu_va == r->stab_cpu[k - 1].gpu_va)) bad++;
        d.gpu_serial++; B[nb].last_use = B[nb - 1].last_use = d.gpu_serial;            /* a frame that reads both */
        heap_Release((ID3D12DescriptorHeap *)h); rootsig_Release((ID3D12RootSignature *)r);
        if (d.gpu_serial > 2) d.done = d.gpu_serial - 2;                                /* the GPU runs two behind */
        mad_mheap_reclaim(&d, 0);                                                      /* Present */
    }
    printf("buffers %s, in the residency set %s, samplers %d, released early %d, bad %d, device refs %d\n",
           live <= 16 ? "given back" : "kept", members <= 16 ? "none left over" : "all", nsmp, early, bad, d.refs);
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, want, what in (('1', 'buffers given back, in the residency set none left over, samplers 3, released early 0, bad 0, device refs 1', '1: 300 heaps and root signatures leave nothing behind'),
                              (None, 'buffers kept, in the residency set all, samplers 900, released early 0, bad 0, device refs 1', 'unset: everything is kept, as before')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D12_DESC_FREE'}
        if value: env['MADEIRA_D3D12_DESC_FREE'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
sys.exit(bool(bad))
