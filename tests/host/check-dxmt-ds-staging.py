#!/usr/bin/env python3
"""dxmt-ds-staging: the real MTLQueryDXGIFormat (dxmt_format.cpp) and GetLinearTextureLayout (d3d11_resource_helper.cpp):
a STAGING texture in a depth-stencil format has the layout Direct3D gives it."""
import os, pathlib, re, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
root = dxmt_patched.root()
src = root / 'dxmt/src'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


def cut(text, start, opening='{', closing='}'):
    """The source from `start` to the brace that closes the first one after it."""
    begin = text.index(start)
    i = text.index(opening, begin)
    depth = 0
    while True:
        depth += (text[i] == opening) - (text[i] == closing)
        i += 1
        if not depth:
            return text[begin:i]


def run(code, env=None, files=(), flags=()):
    """Builds and runs `code`; gives (exit code or 'hang', output)."""
    cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
    if not cxx:
        print('SKIP: no C++ compiler')
        sys.exit(1 if failures else 0)
    with tempfile.TemporaryDirectory() as d:
        d = pathlib.Path(d)
        for name, body in files:
            (d / name).write_text(body)
        (d / 'm.cpp').write_text(code)
        r = subprocess.run([cxx, '-std=c++20', '-w', '-O1', *flags, f'-I{d}', str(d / 'm.cpp'), '-o', str(d / 'm'), '-pthread'],
                           capture_output=True, text=True)
        if r.returncode:
            print(r.stderr[-3000:])
            check(False, 'the cut-out source builds on the host')
            sys.exit(1)
        try:
            r = subprocess.run([str(d / 'm')], env={**os.environ, **(env or {})}, capture_output=True, text=True, timeout=20)
        except subprocess.TimeoutExpired:
            return 'hang', ''
        return r.returncode, r.stdout.strip()


ENV = '''
#include <cstdlib>
#include <string>
namespace dxmt::env { inline std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } }
'''

fmt = (src / 'dxmt/dxmt_format.cpp').read_text(encoding='utf-8')
cases = ''
for f in ('DXGI_FORMAT_R32G8X24_TYPELESS', 'DXGI_FORMAT_D32_FLOAT_S8X24_UINT', 'DXGI_FORMAT_R24G8_TYPELESS', 'DXGI_FORMAT_D24_UNORM_S8_UINT', 'DXGI_FORMAT_R24_UNORM_X8_TYPELESS'):
    cases += '  ' + cut(fmt, f'case {f}: {{') + '\n'
helper = ''
if 'DepthStencilStaging() {' in fmt:
    helper = cut(fmt, 'static bool\nDepthStencilStaging() {')
hpp = (src / 'dxmt/dxmt_format.hpp').read_text(encoding='utf-8')
flags = cut(hpp, 'enum MTL_DXGI_FORMAT_FLAG') + ';'
layout = (src / 'd3d11/d3d11_resource_helper.cpp').read_text(encoding='utf-8')
layout = cut(layout[layout.index('const D3D11_TEXTURE2D_DESC1 &Desc, uint32_t level, uint32_t &BytesPerRow'):], '{')
ctx = (src / 'd3d11/d3d11_context_impl.cpp').read_text(encoding='utf-8')
upd = ctx[ctx.index('class TextureUpdateCommand {'):]
upd = upd[upd.index('    if (DstFormat.PixelFormat == WMTPixelFormatInvalid || DstFormat.BytesPerTexel == 0)'):upd.index('    switch (Dst_.Dimension) {')]
MAIN = ENV + '''
#include <algorithm>
#include <cstdint>
#include <cstdio>
namespace env = dxmt::env;
#define ERR(...) ((void)0)
#define D3D11_ASSERT(x) ((void)0)
#define FAILED(x) ((x) < 0)
typedef int HRESULT; enum { S_OK = 0, E_FAIL = -1 };
enum { DXGI_FORMAT_R32G8X24_TYPELESS = 19, DXGI_FORMAT_D32_FLOAT_S8X24_UINT = 20, DXGI_FORMAT_R24G8_TYPELESS = 44, DXGI_FORMAT_D24_UNORM_S8_UINT = 45, DXGI_FORMAT_R24_UNORM_X8_TYPELESS = 46, DXGI_FORMAT_NV12 = 103 };
enum { WMTPixelFormatInvalid, WMTPixelFormatDepth32Float_Stencil8, WMTPixelFormatR32X8X32, WMTPixelFormatR8Unorm, WMTPixelFormatRG8Unorm };
''' + flags + '''
struct MTL_DXGI_FORMAT_DESC { int PixelFormat; uint32_t BytesPerTexel, PlanarCount; int Flag; };
''' + helper + '''
struct Metal { unsigned minimumLinearTextureAlignmentForPixelFormat(int) { return 256; } };
static int MTLQueryDXGIFormat(Metal, unsigned format, MTL_DXGI_FORMAT_DESC &description) {
  description = {};
  switch (format) {
''' + cases + '''  }
  return 0;
}
struct Dev { Metal GetMTLDevice() { return {}; } };
struct D3D11_TEXTURE2D_DESC1 { unsigned Width, Height, Format; };
static bool Nv12Enabled() { return false; }
static unsigned align(unsigned v, unsigned a) { return (v + a - 1) / a * a; }
static void GetMipmapSize(const D3D11_TEXTURE2D_DESC1 *d, unsigned l, uint32_t *w, uint32_t *h, uint32_t *z) { *w = std::max(1u, d->Width >> l); *h = std::max(1u, d->Height >> l); *z = 1; }
static HRESULT Layout(Dev *pDevice, const D3D11_TEXTURE2D_DESC1 &Desc, uint32_t level, uint32_t &BytesPerRow, uint32_t &BytesPerImage, uint32_t &BytesPerSlice, bool Aligned) ''' + layout[layout.index('{'):] + '''
struct U { bool Invalid = true; void f(MTL_DXGI_FORMAT_DESC DstFormat) {
''' + upd + '''    Invalid = false; } };
int main() {
  Dev d;
  for (unsigned f : {19u, 20u, 44u, 45u}) {
    uint32_t r = 0, i = 0, s = 0; HRESULT hr = Layout(&d, {100, 10, f}, 0, r, i, s, true);
    MTL_DXGI_FORMAT_DESC q; MTLQueryDXGIFormat({}, f, q); U u; u.f(q);
    printf("%u: %s %u %u linear %d d24 %d update %d\\n", f, hr ? "fails" : "ok", r, i, !!(q.Flag & MTL_DXGI_FORMAT_EMULATED_LINEAR_DEPTH_STENCIL), !!(q.Flag & MTL_DXGI_FORMAT_EMULATED_D24), !u.Invalid);
  }
}
'''
r, out = run(MAIN)
want = ['19: ok 800 8000 linear 1 d24 0 update 1', '20: ok 800 8000 linear 1 d24 0 update 0', '44: ok 400 4000 linear 1 d24 1 update 1', '45: ok 400 4000 linear 1 d24 1 update 0']
for g, x in zip(out.split('\n'), want):
    check(g == x, f'{g} (wanted {x})')
check(len(out.split('\n')) == 4, 'every format ran')
r, out = run(MAIN, {'MADEIRA_DXMT_DS_STAGING': '0'})
check('20: fails' in out and '45: fails' in out, 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
