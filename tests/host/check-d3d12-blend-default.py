#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""blend-default (madeira-d3d12/src/pe/madeira_d3d12.c): the blend factor a draw runs with, for lists that never call
OMSetBlendFactor, call it with NULL, or call it with a value. The recorder, the start of the replay, its MC_BLEND_FACTOR case and
the part of exec_draw that sends the factor are cut out of the source and run on this host. No GPU, no Wine."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
src = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8')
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
ex, draw = func('mad_exec_list'), func('exec_draw')
start = between(ex, '    memset(&e, 0, sizeof e);', '    if (g_skin_now)')
start = '\n'.join(x for x in start.split('\n') if 'memset(&e' in x or 'blend' in x)
case = between(ex, '        case MC_BLEND_FACTOR:', '        case MC_DISPATCH:')
send = between(draw, '    if (e->has_blend) {', '    c_ras = e->pso->raster;')
code = r'''
#include <stdio.h>
#include <string.h>
#include <assert.h>
typedef unsigned UINT, DWORD; typedef float FLOAT; typedef unsigned char uint8_t;
#define STDMETHODCALLTYPE
#define d3d12_log(...) ((void)0)
static const char *g_env = "";
static DWORD GetEnvironmentVariableA(const char *k, char *v, DWORD n) { assert(!strcmp(k, "MADEIRA_D3D12_BLEND_DEFAULT")); strcpy(v, g_env); return (DWORD)strlen(g_env); }
typedef struct ID3D12GraphicsCommandList ID3D12GraphicsCommandList; enum mad_ck { MC_BLEND_FACTOR };
struct mad_cmd { enum mad_ck kind; union { struct { float rgba[4]; } blend; } u; };
struct mad_list { struct mad_cmd c; int n; };
static struct mad_cmd *mad_list_push(struct mad_list *l, enum mad_ck k) { l->n++; l->c.kind = k; return &l->c; }
struct mad_exec { float blend[4]; int has_blend; UINT stencil_ref; };
enum { WMTRenderCommandSetBlendFactorAndStencilRef }; struct bl { int type; float red, green, blue, alpha; uint8_t stencil_ref; };
static float metal[4];   /* what the encoder holds; a new one holds 0,0,0,0 */
#define MAD_APPEND(b) (metal[0] = (b)->red, metal[1] = (b)->green, metal[2] = (b)->blue, metal[3] = (b)->alpha)
static int mad_dd_blend(void *d, const float *c, uint8_t r) { return 1; }
''' + func('mad_blend_default_on', False) + func('list_OMSetBlendFactor') + r'''
static void draw(struct mad_exec *e) { struct bl c_bl; void *dd = NULL;
''' + send + r'''
}
static void list(const struct mad_list *l) {   /* one replay on a new encoder */
    struct mad_exec e; int i;
    memset(metal, 0, sizeof metal);
''' + start + r'''
    for (i = 0; i < l->n; i++) { const struct mad_cmd *c = &l->c; switch (c->kind) {
''' + case + r'''
    } }
    draw(&e);
}
int main(int c, char **v) {
    struct mad_list l; const float set[4] = { 0.25f, 0.5f, 0.75f, 0.0f }; int i;
    g_env = v[1];
    memset(&l, 0, sizeof l); list(&l); printf("%g,%g,%g,%g", metal[0], metal[1], metal[2], metal[3]);
    l.n = 0; list_OMSetBlendFactor((void *)&l, NULL); list(&l); for (i = 0; i < 4; i++) assert(metal[i] == 1.0f);
    l.n = 0; list_OMSetBlendFactor((void *)&l, set); list(&l); assert(!memcmp(metal, set, sizeof set));
    l.n = 0; list(&l); printf(" %g", metal[0]);   /* the next list does not inherit it */
    return 0;
}
'''
with tempfile.TemporaryDirectory() as t:
    t = Path(t); (t / 't.c').write_text(code)
    p = subprocess.run([shutil.which('clang') or shutil.which('gcc') or 'cc', '-O1', '-g', '-w', '-o', str(t / 't'), str(t / 't.c')], capture_output=True, text=True)
    if p.returncode: print(p.stderr[:3000])
    def run(env):
        r = subprocess.run([str(t / 't'), env], capture_output=True, text=True, timeout=60) if not p.returncode else None
        print('   blend factor of a list that sets none:', r.stdout if r else '-', r.stderr[-300:] if r else '')
        return r.stdout if r and not r.returncode else ''
    check('a list that never calls OMSetBlendFactor draws with 1,1,1,1', run('') == '1,1,1,1 1')
    check('0: 0,0,0,0, as before', run('0') == '0,0,0,0 0')
sys.exit(bool(bad))
