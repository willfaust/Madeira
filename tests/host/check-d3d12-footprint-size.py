#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""d3d12-footprint-size (madeira-d3d12/src/pe/madeira_d3d12.c): the changed code cut out of the source and run on this host under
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

body = re.search(r'^static UINT64 mad_align\(.*\n', src, re.M)[0] + func('mad_footprint_size_on') + func('device_GetCopyableFootprints')
dec = func('mad_bc_upload_decoded'); a = dec.index('    {   /* d3d12-footprint-size'); past = dec[a:dec.index('    if (past) {', a)]
code = PRE + r"""
typedef int DXGI_FORMAT; enum { R8 = 1, RGBA8, BC1, BC7 }; typedef struct ID3D12Device ID3D12Device;
enum { D3D12_RESOURCE_DIMENSION_BUFFER = 1, D3D12_RESOURCE_DIMENSION_TEXTURE2D = 3, D3D12_RESOURCE_DIMENSION_TEXTURE3D = 4 };
#define D3D12_TEXTURE_DATA_PITCH_ALIGNMENT 256
#define D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT 512
typedef struct { int Dimension; UINT64 Width; UINT Height; UINT16 DepthOrArraySize, MipLevels; DXGI_FORMAT Format; } D3D12_RESOURCE_DESC;
typedef struct { UINT64 Offset; struct { DXGI_FORMAT Format; UINT Width, Height, Depth, RowPitch; } Footprint; } D3D12_PLACED_SUBRESOURCE_FOOTPRINT;
static const D3D12_RESOURCE_DESC *mad_desc_mips(const D3D12_RESOURCE_DESC *d, D3D12_RESOURCE_DESC *t) { return d; }
static int mad_bc_footprint_align(void) { return 1; }
static void mad_format_info(DXGI_FORMAT f, UINT *b, UINT *k) { *k = f >= BC1 ? 4 : 1; *b = f == BC1 ? 8 : f == BC7 ? 16 : f == RGBA8 ? 4 : 1; }
struct mad_resource { UINT64 size; D3D12_RESOURCE_DESC desc; }; struct mad_cmd { struct { struct { UINT64 off; UINT row, rows; } bt; } u; };
""" + body + r"""
static int past_end(struct mad_resource *t, struct mad_resource *b, const struct mad_cmd *c, UINT cw, UINT ch, UINT cd) { int past; """ + past + r""" return past; }
/* D3D12's rule, written independently (vkd3d computes the same) */
static UINT64 ref(const D3D12_RESOURCE_DESC *d, UINT first, UINT n, UINT64 base, UINT64 *off) {
    UINT64 at = 0, total = 0; UINT i, b, k; mad_format_info(d->Format, &b, &k);
    for (i = 0; i < n; i++) { UINT m = (first + i) % (d->MipLevels ? d->MipLevels : 1); UINT64 w = d->Width >> m, h = d->Height >> m, z = d->Dimension == 4 ? d->DepthOrArraySize >> m : 1, rb, p;
        if (!w) w = 1; if (!h) h = 1; if (!z) z = 1; rb = (w + k - 1) / k * b; p = (rb + 255) / 256 * 256; h = (h + k - 1) / k;
        at = (total + 511) / 512 * 512; off[i] = base + at; total = at + (z - 1) * h * p + (h - 1) * p + rb; }
    return total;
}
int main(int c, char **v) {
    int on; unsigned t, wrong = 0; D3D12_PLACED_SUBRESOURCE_FOOTPRINT l[16]; UINT64 total, off[16]; g_env = v[1]; on = strcmp(v[1], "0") != 0;
    { D3D12_RESOURCE_DESC d = { 1, 7000, 1, 1, 1, 0 }; device_GetCopyableFootprints(NULL, &d, 0, 1, 0, l, NULL, NULL, &total); assert(total == (on ? 7000 : 7168)); }
    srand(3);
    for (t = 0; t < 200000; t++) {
        D3D12_RESOURCE_DESC d; UINT n, k; UINT64 base = (UINT64)(rand() % 4) * 256;
        d.Format = 1 + rand() % 4; d.Dimension = rand() % 3 ? 3 : 4; d.Width = 1 + rand() % 300; d.Height = 1 + rand() % 300; d.DepthOrArraySize = 1 + rand() % 5; d.MipLevels = 1 + rand() % 4;
        n = 1 + rand() % d.MipLevels;
        device_GetCopyableFootprints(NULL, &d, 0, n, base, l, NULL, NULL, &total);
        k = ref(&d, 0, n, base, off) != total; for (UINT i = 0; i < n; i++) k |= off[i] != l[i].Offset; wrong += k;
        if (d.Format >= BC1) {   /* every level of an exactly sized buffer still decodes, and one byte less does not */
            struct mad_resource tx = { 0, d }, b; UINT i = n - 1, bb, kk; struct mad_cmd cm; UINT w = d.Width >> i, h = d.Height >> i, z = d.Dimension == 4 ? d.DepthOrArraySize >> i : 1;
            if (!w) w = 1; if (!h) h = 1; if (!z) z = 1; mad_format_info(d.Format, &bb, &kk);
            cm.u.bt.off = l[i].Offset; cm.u.bt.row = l[i].Footprint.RowPitch; cm.u.bt.rows = (h + 3) / 4; b.size = base + total;
            assert(!past_end(&tx, &b, &cm, w, h, z)); b.size--; assert(past_end(&tx, &b, &cm, w, h, z));
        }
    }
    printf("%s\n", wrong ? "differs" : "exact"); return 0;
}
"""
for env, want, what in (('', 'exact', 'unset: 200000 random textures get D3D12\'s total and offsets; exactly sized BC buffers decode'), ('1', 'exact', '1: the same'),
                        ('0', 'differs', '0: as before (7168 for 7000 bytes)')):
    check(what, run(code, env) == [want])
sys.exit(bool(bad))
