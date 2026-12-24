#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""d3d12-empty-scissor (madeira-d3d12/src/pe/madeira_d3d12.c): the changed code cut out of the source and run on this host under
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

draw = func('exec_draw'); a = draw.index('    if (!va && e->has_sc && mad_empty_scissor_on()) {'); skip = draw[a:draw.index('    dd = mad_dd_begin(', a)]
check('decided after the pass is begun and before the draw is encoded', draw.rindex('if (!exec_begin_render(e))') < a < draw.index('exec_arg_slot(e') and draw.index('tess_go:') < a)
a = draw.index('        LONG x0, y0, x1, y1;\n        if (mad_sc_cut(&e->sc, tw, th'); enc = draw[a:draw.index('    memset(sb, 0', a)]
code = PRE + r"""
typedef struct { LONG left, top, right, bottom; } D3D12_RECT; typedef struct ID3D12GraphicsCommandList ID3D12GraphicsCommandList; enum mad_ck { MC_SCISSOR };
struct mad_cmd { union { D3D12_RECT scissor; struct { D3D12_RECT r; UINT n, at; } scs; } u; }; struct mad_list { struct mad_cmd c; int pushed; };
static struct mad_cmd *mad_list_push(struct mad_list *l, enum mad_ck k) { l->pushed++; return &l->c; }
struct mad_exec { int has_sc; D3D12_RECT sc; UINT enc_w, enc_h; };
static volatile LONG g_empty_scissor;
enum { va = 0 };   /* one rectangle; arrays: check-d3d12-viewport-arrays.py, and here as with MADEIRA_D3D12_VIEWPORT_ARRAYS = 0 */
static int mad_vp_arrays_on(void) { return 0; }
static int mad_list_vp_array(struct mad_list *l, const void *p, UINT bytes, UINT *at) { return 0; }
enum { WMTRenderCommandSetScissorRect }; struct sc { int type; struct { UINT64 x, y, width, height; } scissor_rect; };
static struct { LONG x, y, w, h; } metal;   /* what the encoder holds */
#define MAD_APPEND(c) (metal.x = (LONG)(c)->scissor_rect.x, metal.y = (LONG)(c)->scissor_rect.y, metal.w = (LONG)(c)->scissor_rect.width, metal.h = (LONG)(c)->scissor_rect.height)
static int drawn;
static int mad_dd_sc(void *d, void *r) { return 1; }
""" + func('mad_empty_scissor_on') + func('mad_sc_cut') + func('list_RSSetScissorRects') + r"""
static void one(struct mad_exec *e) { struct sc c_sc; UINT tw = e->enc_w, th = e->enc_h; void *dd = NULL; drawn = 0; """ + skip + "    if (e->has_sc) {\n" + enc + r""" drawn = 1; }
int main(int c, char **v) {
    int on, t; struct mad_exec e = { 0, {0}, 1000, 600 }; struct mad_list l = {0}; g_env = v[1]; on = strcmp(v[1], "0") != 0;
    D3D12_RECT a = { 100, 100, 300, 200 }, empty = { 100, 250, 300, 250 }, two[2] = { { 0, 0, 0, 0 }, { 0, 0, 50, 50 } }; metal.w = 1000; metal.h = 600;
    one(&e); assert(drawn);                                   /* no scissor set: as before */
    e.has_sc = 1; e.sc = a; one(&e); assert(drawn && metal.x == 100 && metal.w == 200);
    e.sc = empty; one(&e); assert(drawn == !on);
    e.sc = a; one(&e); assert(drawn && metal.w == 200);       /* the next draw is whole */
    list_RSSetScissorRects((void *)&l, 1, &empty); assert(l.pushed == 1);
    list_RSSetScissorRects((void *)&l, 2, two); assert(l.pushed == (on ? 1 : 2));
    srand(5);
    for (t = 0; t < 300000; t++) {
        LONG x0 = rand() % 1400 - 200, y0 = rand() % 1000 - 200, x1 = x0 + rand() % 500 - 60, y1 = y0 + rand() % 500 - 60; int px = rand() % 1000, py = rand() % 600;
        e.sc = (D3D12_RECT){ x0, y0, x1, y1 }; one(&e);
        { int in = px >= x0 && px < x1 && py >= y0 && py < y1, got = drawn && px >= metal.x && px < metal.x + metal.w && py >= metal.y && py < metal.y + metal.h;
          if (on) assert(in == got); }
    }
    puts("ok"); return 0;
}
"""
for env, what in (('', 'unset: a pixel is drawn exactly when it is inside the rectangle (300000 random ones)'), ('1', '1: the same'), ('0', '0: an empty rectangle keeps the one before, as before')):
    check(what, run(code, env) == ['ok'])
sys.exit(bool(bad))
