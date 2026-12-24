#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""copy-bc-blocks (madeira-d3d12/src/pe/madeira_d3d12.c): CopyTextureRegion between textures, from the recorder to the Metal blit
commands, cut out of the source and run on this host against a model of Metal's blit encoder that checks Metal's rules (one pixel
format, whole blocks or up to the edge, inside the level) and moves the blocks. Compressed to uncompressed, the other way, and
compressed to compressed, all levels, whole and with boxes; the result is compared with D3D12's. No GPU, no Wine."""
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
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
case = between(func('exec_copy'), '    case MC_COPY_T2T: {', '    default: return;')
rec = func('list_CopyTextureRegion'); rec = between(rec, '    if (s->texture && d->texture) {', '    list_CopyBufferRegion(')
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include "winemetal.h"
typedef unsigned UINT, DWORD; typedef uint64_t UINT64; typedef int32_t LONG; typedef uint8_t UINT8; typedef uint32_t UINT32;
#define InterlockedIncrement(p) __sync_add_and_fetch(p, 1)
#define d3d12_log(...) ((void)0)
static const char *g_env = "";
static DWORD GetEnvironmentVariableA(const char *k, char *v, DWORD n) { if (strcmp(k, "MADEIRA_D3D12_COPY_BC_BLOCKS")) return 0; strcpy(v, g_env); return (DWORD)strlen(g_env); }
typedef enum { DXGI_FORMAT_UNKNOWN = 0, DXGI_FORMAT_R32G32B32A32_TYPELESS = 1, DXGI_FORMAT_R32G32B32A32_UINT = 3, DXGI_FORMAT_R32G32B32A32_SINT = 4, DXGI_FORMAT_R32G32B32_TYPELESS = 5, DXGI_FORMAT_R32G32B32_SINT = 8,
    DXGI_FORMAT_R16G16B16A16_TYPELESS = 9, DXGI_FORMAT_R32G32_UINT = 17, DXGI_FORMAT_R32G32_SINT = 18, DXGI_FORMAT_R32G8X24_TYPELESS = 19, DXGI_FORMAT_X32_TYPELESS_G8X24_UINT = 22, DXGI_FORMAT_R10G10B10A2_TYPELESS = 23, DXGI_FORMAT_X24_TYPELESS_G8_UINT = 47,
    DXGI_FORMAT_R8G8_TYPELESS = 48, DXGI_FORMAT_R16_SINT = 59, DXGI_FORMAT_R8_TYPELESS = 60, DXGI_FORMAT_A8_UNORM = 65, DXGI_FORMAT_R9G9B9E5_SHAREDEXP = 67, DXGI_FORMAT_R8G8_B8G8_UNORM = 68, DXGI_FORMAT_G8R8_G8B8_UNORM = 69,
    DXGI_FORMAT_BC1_TYPELESS = 70, DXGI_FORMAT_BC1_UNORM = 71, DXGI_FORMAT_BC1_UNORM_SRGB = 72, DXGI_FORMAT_BC2_TYPELESS = 73, DXGI_FORMAT_BC3_UNORM_SRGB = 78, DXGI_FORMAT_BC4_TYPELESS = 79, DXGI_FORMAT_BC4_SNORM = 81,
    DXGI_FORMAT_BC5_TYPELESS = 82, DXGI_FORMAT_BC5_SNORM = 84, DXGI_FORMAT_B5G6R5_UNORM = 85, DXGI_FORMAT_B5G5R5A1_UNORM = 86, DXGI_FORMAT_B8G8R8A8_UNORM = 87, DXGI_FORMAT_B8G8R8X8_UNORM_SRGB = 93,
    DXGI_FORMAT_BC6H_TYPELESS = 94, DXGI_FORMAT_BC7_UNORM = 98, DXGI_FORMAT_BC7_UNORM_SRGB = 99, DXGI_FORMAT_B4G4R4A4_UNORM = 115 } DXGI_FORMAT;
enum { D3D12_RESOURCE_DIMENSION_TEXTURE2D = 3, D3D12_RESOURCE_DIMENSION_TEXTURE3D = 4 };
typedef struct { int Dimension; UINT64 Width; UINT Height; uint16_t DepthOrArraySize, MipLevels; DXGI_FORMAT Format; } D3D12_RESOURCE_DESC;
typedef struct { UINT left, top, front, right, bottom, back; } D3D12_BOX;
typedef struct { UINT SubresourceIndex; } D3D12_TEXTURE_COPY_LOCATION;
struct mad_resource { obj_handle_t texture; D3D12_RESOURCE_DESC desc; int is_depth, has_stencil, tex_pf; UINT64 *lv[2][8]; };   /* lv[slice][level]: one word per block or texel */
enum mad_ck { MC_COPY_T2T };
struct mad_cmd { enum mad_ck kind; union { struct { struct mad_resource *dst, *src; UINT dlevel, dslice, slevel, sslice; UINT w, h, d; UINT dx, dy, dz, sx, sy, sz; UINT dplane, splane; } tt; } u; };
struct mad_list { struct mad_cmd c; };
static struct mad_cmd *mad_list_push(struct mad_list *l, enum mad_ck k) { memset(&l->c, 0, sizeof l->c); l->c.kind = k; return &l->c; }
struct mad_device { obj_handle_t mtl_device; }; struct mad_queue { struct mad_device *device; };
struct mad_exec { struct mad_queue *q; obj_handle_t benc; };
#define MAD_SKIP(e) (skipped++)
static int skipped, native_bc = 1; static const char *rule;
static int mad_bgra4_on(void) { return 1; }
static UINT mad_blk(const struct mad_resource *r);
bool MTLDevice_supportsBCTextureCompression(obj_handle_t d) { return native_bc; }
static UINT64 *stage; static UINT64 stage_len; static int stages, enc_no = 1, stage_enc;
obj_handle_t MTLDevice_newBuffer(obj_handle_t d, struct WMTBufferInfo *bi) { stage_len = bi->length; stage = calloc(1, bi->length); stages++; return 77; }
void NSObject_release(obj_handle_t o) { assert(o == 77); stages--; }
static void exec_end(struct mad_exec *e) { e->benc = 0; }
static int exec_begin_blit(struct mad_exec *e) { if (!e->benc) e->benc = (obj_handle_t)++enc_no; return 1; }
static void exec_copy_aspect(struct mad_exec *e, const struct mad_cmd *c) { abort(); }
static void mad_mip_dims(const struct mad_resource *r, UINT level, UINT *w, UINT *h, UINT *d);
static struct mad_resource *tex[3];
static UINT mad_blk(const struct mad_resource *r) { int f = r->desc.Format; return (f >= 70 && f <= 84) || (f >= 94 && f <= 99) ? 4 : 1; }
static UINT unit(const struct mad_resource *r) { int f = r->desc.Format; return f == 17 || (f >= 70 && f <= 72) || (f >= 79 && f <= 81) ? 8 : 16; }
/* Metal's rules for one side of a copy; returns the level's words and its width in blocks. */
static UINT64 *side(obj_handle_t h, UINT slice, UINT level, struct WMTOrigin o, struct WMTSize z, UINT *pitch, UINT *bw, UINT *bh, UINT *bx, UINT *by) {
    struct mad_resource *r = tex[h]; UINT b = mad_blk(r), w, ht, d;
    mad_mip_dims(r, level, &w, &ht, &d);
    if (o.x + z.width > w || o.y + z.height > ht) { rule = "the copy runs past the level"; return NULL; }
    if (o.x % b || o.y % b || (z.width % b && o.x + z.width != w) || (z.height % b && o.y + z.height != ht)) { rule = "not whole blocks"; return NULL; }
    *pitch = (w + b - 1) / b; *bw = (z.width + b - 1) / b; *bh = (z.height + b - 1) / b; *bx = o.x / b; *by = o.y / b;
    return r->lv[slice][level];
}
void MTLBlitCommandEncoder_encodeCommands(obj_handle_t enc, const struct wmtcmd_base *c) {
    UINT p, w, h, x, y, i, j, p2, w2, h2, x2, y2; UINT64 *t, *t2;
    if (rule) return;
    if (c->type == WMTBlitCommandCopyFromTextureToTexture) {
        const struct wmtcmd_blit_copy_from_texture_to_texture *k = (const void *)c;
        if (tex[k->src]->tex_pf != tex[k->dst]->tex_pf) { rule = "a texture copy between two pixel formats"; return; }
        t = side(k->src, k->src_slice, k->src_level, k->src_origin, k->src_size, &p, &w, &h, &x, &y); if (!t) return;
        t2 = side(k->dst, k->dst_slice, k->dst_level, k->dst_origin, k->src_size, &p2, &w2, &h2, &x2, &y2); if (!t2) return;
        for (j = 0; j < h; j++) for (i = 0; i < w; i++) t2[(y2 + j) * p2 + x2 + i] = t[(y + j) * p + x + i];
    } else if (c->type == WMTBlitCommandCopyFromTextureToBuffer) {
        const struct wmtcmd_blit_copy_from_texture_to_buffer *k = (const void *)c; UINT u = unit(tex[k->src]);
        t = side(k->src, k->slice, k->level, k->origin, k->size, &p, &w, &h, &x, &y); if (!t) return;
        if (k->bytes_per_row < w * u || k->bytes_per_image < k->bytes_per_row * h || k->offset + (UINT64)k->bytes_per_image * k->size.depth > stage_len) { rule = "buffer layout"; return; }
        for (j = 0; j < h; j++) for (i = 0; i < w; i++) *(UINT64 *)((char *)stage + k->offset + j * k->bytes_per_row + i * u) = t[(y + j) * p + x + i];
        stage_enc = (int)enc;
    } else {
        const struct wmtcmd_blit_copy_from_buffer_to_texture *k = (const void *)c; UINT u = unit(tex[k->dst]);
        assert(c->type == WMTBlitCommandCopyFromBufferToTexture && k->src == 77 && stages == 1);
        if (stage_enc == (int)enc) { rule = "written and read in one encoder"; return; }
        t = side(k->dst, k->slice, k->level, k->origin, k->size, &p, &w, &h, &x, &y); if (!t) return;
        if (k->bytes_per_row < w * u) { rule = "buffer layout"; return; }
        for (j = 0; j < h; j++) for (i = 0; i < w; i++) t[(y + j) * p + x + i] = *(UINT64 *)((char *)stage + k->src_offset + j * k->bytes_per_row + i * u);
    }
}
''' + func('mad_format_info') + func('mad_bc_clip') + func('mad_subresource_plane') + func('mad_mip_dims') + func('mad_copy_bc_blocks_on', False) \
    + func('exec_copy_blocks', False) + r'''
static void record(struct mad_list *l, struct mad_resource *d, struct mad_resource *s, const D3D12_TEXTURE_COPY_LOCATION *dst, UINT x, UINT y, UINT z, const D3D12_TEXTURE_COPY_LOCATION *src, const D3D12_BOX *box) {
    struct mad_cmd *c;
''' + rec + r'''
}
static void run(struct mad_exec *e, const struct mad_cmd *c) { switch (c->kind) {
''' + case + r'''
    } }
static UINT64 nextv = 1;
static struct mad_resource *mk(UINT h, UINT f, UINT w, UINT ht) {
    struct mad_resource *r = calloc(1, sizeof *r); UINT i, s, bw, bh, d, mw, mh;
    r->texture = h; r->desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D; r->desc.Width = w; r->desc.Height = ht; r->desc.DepthOrArraySize = 2; r->desc.Format = f; r->tex_pf = (int)f;
    for (i = 1; (w >> i) || (ht >> i); i++) ; r->desc.MipLevels = (uint16_t)i; assert(i <= 8);
    for (s = 0; s < 2; s++) for (i = 0; i < r->desc.MipLevels; i++) {
        mad_mip_dims(r, i, &mw, &mh, &d); bw = (mw + mad_blk(r) - 1) / mad_blk(r); bh = (mh + mad_blk(r) - 1) / mad_blk(r);
        r->lv[s][i] = malloc(bw * bh * 8); for (d = 0; d < bw * bh; d++) r->lv[s][i][d] = nextv++;
    }
    return r;
}
static UINT rnd(UINT n) { return (UINT)rand() % n; }
int main(int argc, char **argv) {
    static const UINT pairs[][2] = { { 3, 98 }, { 98, 3 }, { 17, 71 }, { 71, 17 }, { 98, 98 }, { 71, 71 }, { 3, 3 } };
    struct mad_device dev = { 1 }; struct mad_queue q = { &dev }; struct mad_exec e = { &q, 0 }; struct mad_list l; UINT t, done = 0;
    g_env = argv[1]; native_bc = argc < 3; srand(3);
    for (t = 0; t < 40000; t++) {
        const UINT *pr = pairs[rnd(argc < 3 ? 7 : 4)]; UINT s_bc = pr[0] >= 70, d_bc = pr[1] >= 70, sb = s_bc ? 4 : 1, db = d_bc ? 4 : 1, ns, nd, sl, dl, sx, sy, dx, dy, bw, bh, i, j, w, h, d, sbw, sbh, dbw, dbh, whole = rnd(2);
        struct mad_resource *s = tex[1] = mk(1, pr[0], s_bc ? 4 * (1 + rnd(32)) : 1 + rnd(32), s_bc ? 4 * (1 + rnd(32)) : 1 + rnd(32));
        struct mad_resource *r = tex[2] = mk(2, pr[1], d_bc ? 4 * (1 + rnd(32)) : 1 + rnd(32), d_bc ? 4 * (1 + rnd(32)) : 1 + rnd(32));
        D3D12_TEXTURE_COPY_LOCATION a, b; D3D12_BOX box; UINT64 *want, *got, *from;
        sl = rnd(s->desc.MipLevels); dl = rnd(r->desc.MipLevels); ns = rnd(2); nd = rnd(2);
        b.SubresourceIndex = sl + ns * s->desc.MipLevels; a.SubresourceIndex = dl + nd * r->desc.MipLevels;
        mad_mip_dims(s, sl, &w, &h, &d); sbw = (w + sb - 1) / sb; sbh = (h + sb - 1) / sb;
        mad_mip_dims(r, dl, &w, &h, &d); dbw = (w + db - 1) / db; dbh = (h + db - 1) / db;
        if (whole && sbw <= dbw && sbh <= dbh) { sx = sy = 0; bw = sbw; bh = sbh; }
        else { whole = 0; bw = 1 + rnd(sbw < dbw ? sbw : dbw); bh = 1 + rnd(sbh < dbh ? sbh : dbh); sx = rnd(sbw - bw + 1); sy = rnd(sbh - bh + 1); }
        dx = rnd(dbw - bw + 1); dy = rnd(dbh - bh + 1);
        box.left = sx * sb; box.top = sy * sb; box.front = 0; box.right = (sx + bw) * sb; box.bottom = (sy + bh) * sb; box.back = 1;
        want = malloc(dbw * dbh * 8); got = r->lv[nd][dl]; from = s->lv[ns][sl]; memcpy(want, got, dbw * dbh * 8);
        for (j = 0; j < bh; j++) for (i = 0; i < bw; i++) want[(dy + j) * dbw + dx + i] = from[(sy + j) * sbw + sx + i];
        record(&l, r, s, &a, dx * db, dy * db, 0, &b, whole ? NULL : &box);
        rule = NULL; exec_begin_blit(&e); run(&e, &l.c);
        if (rule) { printf("copy %u, format %u -> %u: %s\n", t, pr[0], pr[1], rule); return 1; }
        if (memcmp(want, got, dbw * dbh * 8)) { printf("copy %u, format %u -> %u: other blocks than D3D12\n", t, pr[0], pr[1]); return 1; }
        assert(!stages && !skipped); free(stage); stage = NULL; free(want); done++;
        for (i = 0; i < 2; i++) for (j = 0; j < 8; j++) { free(s->lv[i][j]); free(r->lv[i][j]); } free(s); free(r);
    }
    printf("ok %u\n", done); return 0;
}
'''
with tempfile.TemporaryDirectory() as t:
    t = Path(t); (t / 't.c').write_text(code)
    cc = shutil.which('clang'); std = '-std=gnu11'
    if not cc: cc, std = shutil.which('gcc') or 'cc', '-std=gnu2x'
    p = subprocess.run([cc, std, '-O1', '-g', '-w', '-DDXMT_NATIVE', '-I%s' % (root / 'dxmt/src/winemetal'), '-o', str(t / 't'), str(t / 't.c')], capture_output=True, text=True)
    if p.returncode: print(p.stderr[:3000])
    def run(*a):
        if p.returncode: return ''
        r = subprocess.run([str(t / 't')] + list(a), capture_output=True, text=True, timeout=120)
        print('  ', r.stdout.strip(), r.stderr.strip()[-500:])
        return r.stdout.strip()
    check('40000 random copies: the blocks D3D12 copies, by commands Metal allows', run('') == 'ok 40000')
    check('0: handed to Metal as it is, as before', run('0').startswith('copy 0,'))
    check('a GPU without BC textures (they hold no blocks): as before', 'two pixel formats' in run('', 'nobc'))
check('the switch is in the source, on unless 0', '"MADEIRA_D3D12_COPY_BC_BLOCKS"' in src)
sys.exit(bool(bad))
