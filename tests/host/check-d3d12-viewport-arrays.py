#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""viewport-arrays (madeira-d3d12/src/pe/madeira_d3d12.c): RSSetViewports / RSSetScissorRects with more than one entry, from the
recorder over the replay to the commands a draw sends, cut out of the source and run on this host against a model render encoder.
Every triangle must be cut to the viewport and rectangle its SV_ViewportArrayIndex names. No GPU, no Wine."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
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
draw = func('exec_draw')
drop = between(draw, 'tess_go:\n', '    dd = mad_dd_begin(e->renc);').replace('tess_go:\n', '')
state = between(draw, '#define MAD_APPEND(node)', '    memset(sb, 0, sizeof sb);')
replay = between(func('mad_exec_list'), '        case MC_VP: ', '        case MC_TOPO: ')
dd = re.search(r'^struct mad_dd \{.*?^\};\n', src, re.S | re.M).group(0)
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include "winemetal.h"
typedef unsigned UINT, DWORD; typedef uint64_t UINT64; typedef int32_t LONG; typedef uint8_t UINT8; typedef uint32_t UINT32;
#define STDMETHODCALLTYPE
#define InterlockedIncrement(p) __sync_add_and_fetch(p, 1)
#define d3d12_log(...) ((void)0)
static const char *g_env = "";
static DWORD GetEnvironmentVariableA(const char *k, char *v, DWORD n) { if (strcmp(k, "MADEIRA_D3D12_VIEWPORT_ARRAYS")) return 0; strcpy(v, g_env); return (DWORD)strlen(g_env); }
typedef struct { float TopLeftX, TopLeftY, Width, Height, MinDepth, MaxDepth; } D3D12_VIEWPORT;
typedef struct { LONG left, top, right, bottom; } D3D12_RECT;
typedef struct ID3D12GraphicsCommandList ID3D12GraphicsCommandList;
enum mad_ck { MC_VP, MC_SCISSOR };
struct mad_cmd { enum mad_ck kind; union { D3D12_VIEWPORT vp; D3D12_RECT scissor; struct { D3D12_VIEWPORT vp; UINT n, at; } vps; struct { D3D12_RECT r; UINT n, at; } scs; } u; };
struct mad_list { struct mad_cmd cmds[4000]; unsigned ncmds; UINT32 *cdata; unsigned ncdata, cdcap; };
static struct mad_cmd *mad_list_push(struct mad_list *l, enum mad_ck k) { struct mad_cmd *c = &l->cmds[l->ncmds++]; memset(c, 0, sizeof *c); c->kind = k; return c; }
struct mad_resource { UINT width, height; };
struct mad_exec { struct mad_list *l; D3D12_VIEWPORT vp; int has_vp; D3D12_RECT sc; int has_sc; UINT nvp, nsc; D3D12_VIEWPORT vps[16]; D3D12_RECT scs[16];
                  UINT enc_w, enc_h, enc_nrt; struct mad_resource *enc_rt[8], *enc_depth; obj_handle_t renc; };
static volatile LONG g_empty_scissor; static int g_sc_clamp = 1;
static int mad_sc_pass_clamp_on(void) { return g_sc_clamp; }
''' + dd + func('mad_grow') + func('mad_empty_scissor_on') + func('mad_sc_cut') + func('mad_vp_arrays_on', False) + func('exec_vp_fill', False) \
    + func('exec_set_viewports', False) + func('exec_set_scissors', False) + func('mad_dd_reset') + func('mad_dd_vp') + func('mad_dd_sc') \
    + func('mad_dd_va', False) + func('mad_list_vp_array', False) + func('list_RSSetViewports') + func('list_RSSetScissorRects') + r'''
/* The model encoder. */
static struct { UINT nv, ns; struct WMTViewport v[16]; struct WMTScissorRect s[16]; int sc_set; } metal;
static int sent, drawn;
static void encode(const struct wmtcmd_base *c) {
    for (; c; c = (const struct wmtcmd_base *)c->next.ptr) switch (c->type) {
    case WMTRenderCommandSetViewport: metal.nv = 1; metal.v[0] = ((const struct wmtcmd_render_setviewport *)c)->viewport; sent++; break;
    case WMTRenderCommandSetScissorRect: metal.ns = 1; metal.sc_set = 1; metal.s[0] = ((const struct wmtcmd_render_setscissorrect *)c)->scissor_rect; sent++; break;
    case WMTRenderCommandSetViewports: { const struct wmtcmd_render_setviewports *p = (const void *)c; assert(p->viewport_count <= 16); metal.nv = p->viewport_count; memcpy(metal.v, p->viewports.ptr, metal.nv * sizeof metal.v[0]); sent++; break; }
    case WMTRenderCommandSetScissorRects: { const struct wmtcmd_render_setscissorrects *p = (const void *)c; assert(p->rect_count <= 16); metal.ns = p->rect_count; metal.sc_set = 1; memcpy(metal.s, p->scissor_rects.ptr, metal.ns * sizeof metal.s[0]); sent++; break; }
    default: break;
    }
}
static void one(struct mad_exec *e, struct mad_dd *dd) {
    struct wmtcmd_render_setviewport c_vp; struct wmtcmd_render_setscissorrect c_sc; struct wmtcmd_render_setpso c_pso;
    struct wmtcmd_render_setviewports c_vpa; struct wmtcmd_render_setscissorrects c_sca; struct WMTViewport vpa[16]; struct WMTScissorRect sca[16];
    const int va = e->nvp > 1; struct wmtcmd_base *tail; (void)va; (void)c_vpa; (void)c_sca; (void)vpa; (void)sca;
    drawn = 0;
''' + drop + r'''
    memset(&c_pso, 0, sizeof c_pso); c_pso.type = WMTRenderCommandNop; tail = (struct wmtcmd_base *)&c_pso;
''' + state + r'''
    encode((struct wmtcmd_base *)&c_pso); drawn = 1;
}
static void replay(struct mad_exec *ep, const struct mad_cmd *c) {
#define e (*ep)
    switch (c->kind) {
''' + replay + r'''
    }
#undef e
}
static unsigned rnd(unsigned n) { return (unsigned)rand() % n; }
int main(int argc, char **argv) {
    static struct mad_list l; static struct mad_exec e; static struct mad_dd dd; struct mad_resource rt = { 1000, 600 };
    D3D12_VIEWPORT v[20]; D3D12_RECT r[20]; UINT nv = 0, nr = 0, t, i, use_dd = (UINT)atoi(argv[2]); unsigned long sets = 0, draws = 0;
    int has_sc = 0; (void)argc; g_env = argv[1];
    e.l = &l; e.enc_w = 1000; e.enc_h = 600; e.enc_nrt = 1; e.enc_rt[0] = &rt; srand(7);
    for (t = 0; t < 200000; t++) {
        if (t % 1000 == 0) { l.ncmds = 0; l.ncdata = 0; has_sc = 0; nv = nr = 0; e.has_vp = e.has_sc = 0; e.nvp = e.nsc = 0; memset(&metal, 0, sizeof metal); mad_dd_reset(&dd); }   /* a new list and encoder */
        if (!nv || !rnd(5)) {
            nv = rnd(2) ? 1 : 1 + rnd(18);
            for (i = 0; i < nv; i++) { v[i].TopLeftX = (float)rnd(500); v[i].TopLeftY = (float)rnd(300); v[i].Width = (float)(1 + rnd(500)); v[i].Height = (float)(1 + rnd(300)); v[i].MinDepth = 0; v[i].MaxDepth = rnd(2) ? 1.0f : 0.5f; }
            list_RSSetViewports((void *)&l, nv, v); if (nv > 16) nv = 16;
            replay(&e, &l.cmds[l.ncmds - 1]);
        }
        if (!rnd(6)) {
            unsigned before = l.ncmds;
            nr = rnd(2) ? 1 : 1 + rnd(18); has_sc = 1;
            for (i = 0; i < nr; i++) { r[i].left = (LONG)rnd(1200) - 100; r[i].top = (LONG)rnd(700) - 50; r[i].right = r[i].left + (LONG)rnd(400) - 40; r[i].bottom = r[i].top + (LONG)rnd(400) - 40; }
            list_RSSetScissorRects((void *)&l, nr, r); if (nr > 16) nr = 16;
            if (l.ncmds != before) replay(&e, &l.cmds[l.ncmds - 1]);
        }
        sent = 0; one(&e, use_dd ? &dd : NULL); sets += (unsigned)sent; draws++;
        for (i = 0; i < nv; i++) {   /* a triangle with SV_ViewportArrayIndex = i, one pixel of the pass */
            LONG x = (LONG)rnd(1000), y = (LONG)rnd(600);
            int want = !has_sc || (i < nr && x >= r[i].left && x < r[i].right && y >= r[i].top && y < r[i].bottom), got = drawn;
            if (drawn && (metal.nv != nv || (float)metal.v[i].originX != v[i].TopLeftX || (float)metal.v[i].originY != v[i].TopLeftY || (float)metal.v[i].width != v[i].Width ||
                          (float)metal.v[i].height != v[i].Height || (float)metal.v[i].zfar != v[i].MaxDepth)) {
                printf("draw %u: triangle for viewport %u of %u: Metal holds %u viewports\n", t, i, nv, metal.nv); return 1;
            }
            if (drawn && metal.sc_set) {
                if (metal.ns != metal.nv) { printf("draw %u: %u rectangles for %u viewports\n", t, metal.ns, metal.nv); return 1; }
                got = x >= (LONG)metal.s[i].x && x < (LONG)(metal.s[i].x + metal.s[i].width) && y >= (LONG)metal.s[i].y && y < (LONG)(metal.s[i].y + metal.s[i].height);
                if (metal.s[i].x + metal.s[i].width > 1000 || metal.s[i].y + metal.s[i].height > 600) { printf("draw %u: rectangle outside the pass\n", t); return 1; }
            }
            if (want != got) { printf("draw %u: viewport %u pixel %d,%d drawn %d, D3D12 %d\n", t, i, x, y, got, want); return 1; }
        }
    }
    printf("ok %s\n", use_dd ? (sets < draws ? "elided" : "NOT elided") : "all"); return 0;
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
        if r.stdout.strip()[:2] != 'ok': print('  ', r.stdout.strip(), r.stderr.strip()[-500:])
        return r.stdout.strip()
    check('every triangle is cut to its own viewport and rectangle (200000 random draws)', run('', '0') == 'ok all')
    check('the same with draw-dedup, and repeated state is left out', run('', '1') == 'ok elided')
    if 'MADEIRA_D3D12_VIEWPORT_ARRAYS' in src: check('0: only the first viewport is used, as before', 'Metal holds 1 viewports' in run('0', '0'))
check('the switch is in the source, on unless 0', '"MADEIRA_D3D12_VIEWPORT_ARRAYS"' in src)
sys.exit(bool(bad))
