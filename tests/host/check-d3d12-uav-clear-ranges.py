#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_D3D12_UAV_CLEAR_RANGES (madeira-d3d12/src/pe/madeira_d3d12.c): the depth-window table and the rectangle
clipping, cut out of the source and run on this host under ASan/UBSan. No GPU, no Wine."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
src = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8')
bad = 0
def check(what, ok):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what); bad += not ok
def cut(a, b):
    assert src.count(a) == 1 and src.count(b) == 1, a
    return src[src.index(a):src.index(b)]
check('off unless exactly 1', src.count('GetEnvironmentVariableA("MADEIRA_D3D12_UAV_CLEAR_RANGES"') == 1 and
      "value = (n == 1 && v[0] == '1') ? 1 : 0;" in src)
check('switch off: rectangles ignored and no window recorded', 'if (!rects || !mad_uav_ranges_on()) nrect = 0;' in src and
      'if (range > 0 && mad_uav_ranges_on()) { window.first' in src)
for f in ('CreateConstantBufferView', 'CreateUnorderedAccessView', 'CreateShaderResourceView'):
    body = src[src.index('device_%s(ID3D12Device *This' % f, src.index('/* uav-rect-test:end */')):][:1500]
    check(f + ' forgets the old window of the slot', 'mad_uw_overwrite(h.ptr, 1);' in body)
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
typedef unsigned UINT; typedef unsigned long long UINT64; typedef int DXGI_FORMAT; typedef int SRWLOCK;
typedef struct { int left, top, right, bottom; } D3D12_RECT; typedef int D3D12_DESCRIPTOR_HEAP_TYPE;
#define D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV 0
#define SRWLOCK_INIT 0
#define AcquireSRWLockShared(l) (void)(l)
#define ReleaseSRWLockShared(l) (void)(l)
#define AcquireSRWLockExclusive(l) (void)(l)
#define ReleaseSRWLockExclusive(l) (void)(l)
struct mad_descriptor { UINT64 a, b, c; };
static int fail_grow;
static int mad_grow(void **p, unsigned *cap, unsigned need, size_t sz) { void *q; if (fail_grow) return 0; if (need <= *cap) return 1; q = realloc(*p, need * sz); if (!q) return 0; *p = q; *cap = need; return 1; }
''' + cut('/* uav-window-test:start */', '/* uav-window-test:end */') + cut('/* uav-rect-test:start */', '/* uav-rect-test:end */') + r'''
#define N 64
static struct mad_uav_window model[N];
int main(void) {
    UINT len, l, t, w, h; struct mad_uav_window o; const size_t S = sizeof(struct mad_descriptor); uintptr_t base = 0x100000;
    assert(mad_uav_w_range(8, 0, ~0u, &len) == 0 && len == 8);
    assert(mad_uav_w_range(8, 5, ~0u, &len) == 1 && len == 3);
    assert(mad_uav_w_range(8, 2, 3, &len) == 1 && len == 3);
    assert(mad_uav_w_range(8, 0, 8, &len) == 0);
    assert(mad_uav_w_range(8, 8, 1, &len) == -1 && mad_uav_w_range(8, 0, 0, &len) == -1 && mad_uav_w_range(8, 4, 0xfffffffeu, &len) == -1);
    D3D12_RECT r = { -5, 2, 10, 400 };
    assert(mad_uav_rect(&r, 16, 16, &l, &t, &w, &h) && l == 0 && t == 2 && w == 10 && h == 14);
    D3D12_RECT e = { 5, 5, 5, 9 }, f = { 20, 0, 30, 4 }, g = { -9, -9, -1, -1 };
    assert(!mad_uav_rect(&e, 16, 16, &l, &t, &w, &h) && !mad_uav_rect(&f, 16, 16, &l, &t, &w, &h) && !mad_uav_rect(&g, 16, 16, &l, &t, &w, &h));
    /* random writes, copies (overlapping too) and overwrites against a plain array */
    srand(7);
    for (int step = 0; step < 200000; step++) {
        unsigned d = rand() % N, s = rand() % N, n = 1 + rand() % 12, k = rand() % 3;
        if (k == 0) { struct mad_uav_window x = { base + d * S, 1 + rand() % 5, 1 + rand() % 3, 0, rand() % 7, 1, 2 }; assert(mad_uw_replace(x.slot, 1, 0, &x)); model[d] = x; }
        else if (d + n > N) continue;
        else if (k == 1) { mad_uw_overwrite(base + d * S, n); memset(model + d, 0, n * sizeof *model); }
        else if (s + n <= N) { assert(mad_uw_copy(base + d * S, base + s * S, n, 0)); memmove(model + d, model + s, n * sizeof *model); for (unsigned i = 0; i < n; i++) if (model[d + i].slot) model[d + i].slot = base + (d + i) * S; }
        for (unsigned i = 0; i < N; i++) {
            int got = model[i].slot ? mad_uw_get(base + i * S, model[i].id, model[i].serial, &o) : mad_uw_get(base + i * S, 1, 1, &o);
            assert(got == !!model[i].slot); if (got) assert(!memcmp(&o, &model[i], sizeof o));
        }
    }
    memset(model, 0, sizeof model); mad_uw_overwrite(base, N); assert(g_uw_n == 0 && g_uw_live == 0);
    { struct mad_uav_window x = { base, 9, 4, 0, 1, 1, 2 }; assert(mad_uw_replace(base, 1, 0, &x)); assert(!mad_uw_get(base, 9, 5, &o) && !mad_uw_get(base, 8, 4, &o)); }
    free(g_uw); puts("ok"); return 0;
}
'''
cc = shutil.which('clang') or shutil.which('gcc')
with tempfile.TemporaryDirectory() as tmp:
    c = Path(tmp) / 't.c'; c.write_text(code)
    p = subprocess.run([cc, '-O1', '-g', '-fsanitize=address,undefined', '-fno-sanitize-recover=all', '-o', tmp + '/t', str(c)], capture_output=True, text=True)
    if p.returncode: print(p.stderr[:2000])
    check('compiles', p.returncode == 0)
    if not p.returncode:
        r = subprocess.run([tmp + '/t'], capture_output=True, text=True)
        check('windows and rectangles behave (200000 random steps)', r.returncode == 0 and r.stdout == 'ok\n')
        if r.returncode: print(r.stderr[:1500])
sys.exit(1 if bad else 0)
