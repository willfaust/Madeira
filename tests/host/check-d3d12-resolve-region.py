#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""resolve-region (madeira-d3d12/src/pe/madeira_d3d12.c): ID3D12GraphicsCommandList1::ResolveSubresourceRegion, from the function in
the list's method table over exec_resolve to the texels, cut out of the source and run on this host against a model of a Metal
resolve (the whole level) and texture copy (inside both levels). No GPU, no Wine."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8')
bad = 0
def check(what, ok):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what); bad += not ok
def func(name, need=True):
    m = re.findall(r'^static [^\n;]*\b%s\([^;{]*\) \{[^\n]*\n.*?^\}\n' % name, src, re.S | re.M)
    assert len(m) == 1 or (not m and not need), name
    return m[0] if m else ''
m = re.search(r'g_list_vtbl\.ResolveSubresourceRegion\s*= \(void \*\)(\w+);', src)
entry = m.group(1) if m else 'stub_ID3D12GraphicsCommandList7_ResolveSubresourceRegion'
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include "winemetal.h"
typedef unsigned UINT, DWORD; typedef uint64_t UINT64; typedef int32_t LONG; typedef int64_t LONG64; typedef uint8_t UINT8; typedef uint16_t UINT16;
#define STDMETHODCALLTYPE
#define InterlockedIncrement(p) __sync_add_and_fetch(p, 1)
#define InterlockedExchangeAdd64(p, v) __sync_fetch_and_add(p, v)
#define d3d12_log(...) ((void)0)
static const char *g_env = "";
static DWORD GetEnvironmentVariableA(const char *k, char *v, DWORD n) { if (strcmp(k, "MADEIRA_D3D12_RESOLVE_REGION")) return 0; strcpy(v, g_env); return (DWORD)strlen(g_env); }
typedef int DXGI_FORMAT; typedef enum { D3D12_RESOLVE_MODE_DECOMPRESS, D3D12_RESOLVE_MODE_MIN, D3D12_RESOLVE_MODE_MAX, D3D12_RESOLVE_MODE_AVERAGE } D3D12_RESOLVE_MODE;
enum { D3D12_RESOURCE_DIMENSION_TEXTURE2D = 3, D3D12_RESOURCE_DIMENSION_TEXTURE3D = 4, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = 1, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX = 0 };
typedef struct { int Dimension; UINT64 Width; UINT Height; uint16_t DepthOrArraySize, MipLevels; DXGI_FORMAT Format; struct { UINT Count; } SampleDesc; UINT Flags; } D3D12_RESOURCE_DESC;
typedef struct { LONG left, top, right, bottom; } D3D12_RECT; typedef struct { UINT left, top, front, right, bottom, back; } D3D12_BOX;
typedef struct ID3D12GraphicsCommandList ID3D12GraphicsCommandList; typedef struct ID3D12GraphicsCommandList7 ID3D12GraphicsCommandList7; typedef struct ID3D12Resource ID3D12Resource;
typedef struct { ID3D12Resource *pResource; int Type; UINT SubresourceIndex; } D3D12_TEXTURE_COPY_LOCATION;
struct mad_resource { obj_handle_t texture; D3D12_RESOURCE_DESC desc; int is_depth, borrowed; enum WMTPixelFormat tex_pf; UINT width, height, samples; obj_handle_t resolve_tmp; UINT resolve_tmp_w, resolve_tmp_h, resolve_tmp_pf; };
enum mad_ck { MC_RESOLVE };
struct mad_cmd { enum mad_ck kind; union { struct { struct mad_resource *dst, *src; UINT dlevel, dslice, slevel, sslice; UINT w, h, d; UINT dx, dy, dz, sx, sy, sz; UINT dplane, splane; } tt; } u; };
struct mad_list { struct mad_cmd c; int n; };
static struct mad_cmd *mad_list_push(struct mad_list *l, enum mad_ck k) { memset(&l->c, 0, sizeof l->c); l->n++; return &l->c; }
struct mad_device { obj_handle_t mtl_device; }; struct mad_queue { struct mad_device *device; };
struct mad_rtvp { UINT16 level, slice, layers; };
struct mad_exec { struct mad_queue *q; obj_handle_t benc, cb; int npend, wr_all; struct mad_resource *f6_att[9]; unsigned f6_natt; };
static int skipped, g_enc_seq; static LONG64 g_tr_store;
#define MAD_SKIP(e) (skipped++)
/* textures: one level, one number per texel (a multisampled one: the average of its samples) */
static struct { UINT w, h; int *v; } T[8]; static UINT ntex; static const char *rule;
static obj_handle_t mktex(UINT w, UINT h, int base) { UINT i; T[++ntex].w = w; T[ntex].h = h; T[ntex].v = malloc(w * h * sizeof(int)); for (i = 0; i < w * h; i++) T[ntex].v[i] = base + (int)i; return ntex; }
static void exec_end(struct mad_exec *e) { e->benc = 0; }
static int exec_begin_blit(struct mad_exec *e) { e->benc = 1; return 1; }
static void exec_flush_clear(struct mad_exec *e, int i) { abort(); }
static void mad_tr_pass(void *a, void *b, void *c, UINT d, void *e, void *f) { }
static UINT mad_tr_bpp(UINT p, int s) { return 4; }
static UINT mad_pf_bytes(UINT p) { return 4; }
static obj_handle_t mad_resolve_view(struct mad_resource *r, enum WMTPixelFormat pf, UINT l, UINT s) { return 0; }
static void exec_fence_render(struct mad_exec *e, obj_handle_t enc, int end) { }
static int mad_texinfo_from_desc(const D3D12_RESOURCE_DESC *d, struct WMTTextureInfo *t, enum WMTPixelFormat *pf, int *depth) { memset(t, 0, sizeof *t); t->width = (UINT)d->Width; t->height = d->Height; return 1; }
obj_handle_t MTLDevice_newTexture(obj_handle_t d, struct WMTTextureInfo *t) { return mktex((UINT)t->width, (UINT)t->height, -100000); }
void NSObject_release(obj_handle_t o) { }
void MTLCommandEncoder_endEncoding(obj_handle_t o) { }
obj_handle_t MTLCommandBuffer_renderCommandEncoder(obj_handle_t cb, struct WMTRenderPassInfo *i) {
    obj_handle_t s = i->colors[0].texture, d = i->colors[0].resolve_texture;
    if (T[s].w != T[d].w || T[s].h != T[d].h) { rule = "a resolve into another size"; return 1; }
    memcpy(T[d].v, T[s].v, T[s].w * T[s].h * sizeof(int)); return 1;
}
static void copy(obj_handle_t s, UINT sx, UINT sy, UINT w, UINT h, obj_handle_t d, UINT dx, UINT dy) {
    UINT i, j;
    if (sx + w > T[s].w || sy + h > T[s].h || dx + w > T[d].w || dy + h > T[d].h) { rule = "a copy past a level"; return; }
    for (j = 0; j < h; j++) for (i = 0; i < w; i++) T[d].v[(dy + j) * T[d].w + dx + i] = T[s].v[(sy + j) * T[s].w + sx + i];
}
void MTLBlitCommandEncoder_encodeCommands(obj_handle_t enc, const struct wmtcmd_base *c) {
    const struct wmtcmd_blit_copy_from_texture_to_texture *k = (const void *)c; assert(c->type == WMTBlitCommandCopyFromTextureToTexture);
    copy(k->src, k->src_origin.x, k->src_origin.y, k->src_size.width, k->src_size.height, k->dst, k->dst_origin.x, k->dst_origin.y);
}
static void stub_ID3D12GraphicsCommandList7_ResolveSubresourceRegion(ID3D12GraphicsCommandList7 *This, ID3D12Resource *dst, UINT ds, UINT x, UINT y, ID3D12Resource *src, UINT ss, D3D12_RECT *r, DXGI_FORMAT f, D3D12_RESOLVE_MODE m) { }
static void list_CopyTextureRegion(ID3D12GraphicsCommandList *This, const D3D12_TEXTURE_COPY_LOCATION *d, UINT x, UINT y, UINT z, const D3D12_TEXTURE_COPY_LOCATION *s, const D3D12_BOX *b) {
    struct mad_resource *r = (void *)s->pResource, *q = (void *)d->pResource;
    assert(r->samples == q->samples); copy(r->texture, b ? b->left : 0, b ? b->top : 0, b ? b->right - b->left : r->width, b ? b->bottom - b->top : r->height, q->texture, x, y);
}
''' + func('mad_subresource') + func('mad_mip_dims') + func('exec_resolve') + func('list_ResolveSubresource') + func('mad_resolve_region_on', False) + func('list_ResolveSubresourceRegion', False) + r'''
static UINT rnd(UINT n) { return (UINT)rand() % n; }
static void mk(struct mad_resource *r, UINT w, UINT h, UINT samples, int base) {
    memset(r, 0, sizeof *r); r->texture = mktex(w, h, base); r->width = w; r->height = h; r->samples = samples; r->desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    r->desc.Width = w; r->desc.Height = h; r->desc.DepthOrArraySize = r->desc.MipLevels = 1; r->desc.Format = 28; r->tex_pf = (enum WMTPixelFormat)70; r->desc.Flags = rnd(2);
}
int main(int argc, char **argv) {
    struct mad_device dev = { 1 }; struct mad_queue q = { &dev }; UINT t, i, j; int only_none = argc > 2;
    g_env = argv[1]; srand(9);
    for (t = 0; t < 30000; t++) {
        struct mad_exec e; struct mad_list l; struct mad_resource s, d; D3D12_RECT r; int *want, use, same = rnd(3) == 0; UINT w = 1 + rnd(40), h = 1 + rnd(40), dw = same ? w : 1 + rnd(40), dh = same ? h : 1 + rnd(40), x, y, cw, ch, ms = rnd(4) ? 4 : 1;
        D3D12_RESOLVE_MODE mode = ms == 1 && rnd(2) ? D3D12_RESOLVE_MODE_DECOMPRESS : D3D12_RESOLVE_MODE_AVERAGE;
        memset(&e, 0, sizeof e); e.q = &q; memset(&l, 0, sizeof l); ntex = 0; rule = NULL;
        mk(&s, w, h, ms, 1000); mk(&d, dw, dh, 1, 500000);
        use = !(w <= dw && h <= dh && rnd(2));
        cw = use ? 1 + rnd(w < dw ? w : dw) : w; ch = use ? 1 + rnd(h < dh ? h : dh) : h;
        r.left = use ? (LONG)rnd(w - cw + 1) : 0; r.top = use ? (LONG)rnd(h - ch + 1) : 0; r.right = r.left + (LONG)cw; r.bottom = r.top + (LONG)ch;
        x = rnd(dw - cw + 1); y = rnd(dh - ch + 1);
        want = malloc(dw * dh * sizeof(int)); memcpy(want, T[d.texture].v, dw * dh * sizeof(int));
        for (j = 0; j < ch; j++) for (i = 0; i < cw; i++) want[(y + j) * dw + x + i] = T[s.texture].v[((UINT)r.top + j) * w + (UINT)r.left + i];
        ''' + entry + r'''((void *)&l, (void *)&d, 0, x, y, (void *)&s, 0, use ? &r : NULL, 28, mode);
        if (l.n) exec_resolve(&e, &l.c);
        if (rule || skipped) { printf("resolve %u: %s\n", t, rule ? rule : "skipped"); return 1; }
        if (memcmp(want, T[d.texture].v, dw * dh * sizeof(int))) { printf("resolve %u (%ux%u of %ux%u to %u,%u in %ux%u): not in the destination\n", t, cw, ch, w, h, x, y, dw, dh); return 1; }
        free(want); for (i = 1; i <= ntex; i++) free(T[i].v);
    }
    puts("ok"); return 0;
}
'''
with tempfile.TemporaryDirectory() as t:
    t = Path(t); (t / 't.c').write_text(code)
    cc = shutil.which('clang'); std = '-std=gnu11'
    if not cc: cc, std = shutil.which('gcc') or 'cc', '-std=gnu2x'
    p = subprocess.run([cc, std, '-O1', '-g', '-w', '-DDXMT_NATIVE', '-I%s' % (root / 'dxmt/src/winemetal'), '-o', str(t / 't'), str(t / 't.c')], capture_output=True, text=True)
    if p.returncode: print(p.stderr[:3000])
    def run(env):
        if p.returncode: return ''
        r = subprocess.run([str(t / 't'), env], capture_output=True, text=True, timeout=120)
        print('  ', r.stdout.strip(), r.stderr.strip()[-500:])
        return r.stdout.strip()
    check('30000 random resolves (whole, a rectangle, another place, another size, single-sampled): the texels D3D12 writes, nothing else', run('') == 'ok')
    check('0: nothing is resolved, as before', 'not in the destination' in run('0'))
check('the list method is not the stub', entry == 'list_ResolveSubresourceRegion')
sys.exit(bool(bad))
