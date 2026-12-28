#!/usr/bin/env python3
"""volume-slice-targets: several slices of one 3D texture can be render targets at once; a real double bind is still refused. Compiles the shipped function."""
import os, pathlib, subprocess, sys, tempfile
R = pathlib.Path(__file__).resolve().parents[2]
s = (R / 'dxmt/src/d3d11/d3d11_view.hpp').read_text()
i = s.index('/* volume-slice-targets'); fn = s[i:s.index('\n}\n', i) + 3]
SRC = r'''
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
namespace env { static std::string getEnvVar(const char *n) { const char *v = getenv(n); return v ? v : ""; } }
struct Sub { int id; bool overlapWith(const Sub &o) const { return id == o.id; } };
struct Desc { uint32_t RenderTargetArrayLength, DepthPlane; };
struct D3D11RenderTargetView { int *resource_; Desc pass_desc_; Sub subset_; };
template <typename A, typename B> inline bool CheckOverlap(const A *a, const B *b) { return a && b && a->resource_ == b->resource_ && a->subset_.overlapWith(b->subset_); }
''' + fn + r'''
int main() {
  int r1, r2; auto V = [&](int *r, uint32_t n, uint32_t z, int mip = 0) { return D3D11RenderTargetView{r, {n, z}, {mip}}; };
  auto a = V(&r1, 0, 0), b = V(&r1, 0, 1), b2 = V(&r1, 0, 1), all = V(&r1, 8, 0), other = V(&r2, 0, 1), mip = V(&r1, 0, 1, 1), flat = V(&r2, 0, 0), flat2 = V(&r2, 0, 0);
  D3D11RenderTargetView *none = nullptr;
  printf("%d%d%d%d%d%d%d%d", CheckOverlap(&a, &b), CheckOverlap(&b, &b2), CheckOverlap(&all, &b), CheckOverlap(&b, &all), CheckOverlap(&b, &other), CheckOverlap(&b, &mip), CheckOverlap(&a, none), CheckOverlap(&flat, &flat2));
}
'''
with tempfile.TemporaryDirectory() as d:
    (pathlib.Path(d) / 't.cpp').write_text(SRC)
    subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++20', d + '/t.cpp', '-o', d + '/t'], check=True)
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_VOLUME_SLICES'}
    on = subprocess.check_output([d + '/t'], env=env, text=True)
    off = subprocess.check_output([d + '/t'], env={**env, 'MADEIRA_DXMT_VOLUME_SLICES': '0'}, text=True)
ctx = (R / 'dxmt/src/d3d11/d3d11_context_impl.cpp').read_text()
bad = 0
for good, what in ((on == '01110001', 'two slices pass; the same slice, a slice inside a whole volume and a flat surface twice are refused (%s)' % on),
                   (off == '11110001', 'the off line gives the old answers (%s)' % off),
                   ('CheckOverlap(' in ctx[ctx.index('ValidateMultiOutput('):][:3000], 'the render target check uses it')):
    print(('ok   ' if good else 'FAIL ') + what); bad += not good
print('PASS' if not bad else 'FAILED: %d' % bad); sys.exit(bool(bad))
