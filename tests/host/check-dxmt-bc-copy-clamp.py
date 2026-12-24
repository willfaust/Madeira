#!/usr/bin/env python3
"""dxmt-bc-copy-clamp: the real TextureCopyCommand (d3d11_context_impl.cpp): block-compressed copies into levels that are not
a multiple of 4."""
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

D3D = r'''
#include <algorithm>
#include <cstdint>
#include <cstdio>
typedef unsigned UINT;
struct D3D11_BOX { UINT left, top, front, right, bottom, back; };
struct D3D11_TEXTURE1D_DESC { UINT Width, MipLevels, ArraySize; int Format; };
struct D3D11_TEXTURE2D_DESC1 { UINT Width, Height, MipLevels, ArraySize; int Format; };
struct D3D11_TEXTURE3D_DESC1 { UINT Width, Height, Depth, MipLevels; int Format; };
enum D3D11_RESOURCE_DIMENSION { D3D11_RESOURCE_DIMENSION_UNKNOWN, D3D11_RESOURCE_DIMENSION_BUFFER, D3D11_RESOURCE_DIMENSION_TEXTURE1D, D3D11_RESOURCE_DIMENSION_TEXTURE2D, D3D11_RESOURCE_DIMENSION_TEXTURE3D };
enum { WMTPixelFormatInvalid = 0, MTL_DXGI_FORMAT_BC = 2 };
struct MTL_DXGI_FORMAT_DESC { int PixelFormat; uint32_t BytesPerTexel, Flag; };
struct WMTOrigin { uint64_t x, y, z; };
struct WMTSize { uint64_t width, height, depth; };
struct ID3D11Resource {};
struct Subresource { int Format; uint32_t MipLevel, ArraySlice, Width, Height, Depth; };
template <typename T> T align(T v, T a) { return (v + a - 1) / a * a; }
'''

text = (src / 'd3d11/d3d11_context_impl.cpp').read_text(encoding='utf-8')
MAIN = ENV + D3D + '''
namespace env = dxmt::env;
struct BlitObject { ID3D11Resource *pResource; D3D11_RESOURCE_DIMENSION Dimension; MTL_DXGI_FORMAT_DESC FormatDescription;
  D3D11_TEXTURE1D_DESC Texture1DDesc; D3D11_TEXTURE2D_DESC1 Texture2DDesc; D3D11_TEXTURE3D_DESC1 Texture3DDesc; };
''' + cut(text, 'class TextureCopyCommand {') + ''';
static BlitObject tex(UINT w, UINT h, UINT mips, bool bc) {
  return {nullptr, D3D11_RESOURCE_DIMENSION_TEXTURE2D, {1, bc ? 8u : 4u, bc ? 2u : 0u}, {}, {w, h, mips, 1, 0}, {}};
}
static void show(BlitObject d, UINT ds, UINT x, UINT y, BlitObject s, UINT ss, const D3D11_BOX *b) {
  TextureCopyCommand c(d, ds, x, y, 0, s, ss, b);
  if (c.Invalid) printf("dropped\\n"); else printf("%dx%d\\n", (int)c.SrcSize.width, (int)c.SrcSize.height);
}
int main() {
  D3D11_BOX b4{0, 0, 0, 4, 4, 1}, b52{0, 0, 0, 52, 52, 1}, b8{0, 0, 0, 8, 8, 1};
  show(tex(256, 256, 9, true), 7, 0, 0, tex(4, 4, 1, true), 0, nullptr);      // a whole 4x4 upload texture into the 2x2 level
  show(tex(256, 256, 9, true), 8, 0, 0, tex(256, 256, 1, true), 0, &b4);     // a 4x4 box of an atlas into the 1x1 level
  show(tex(100, 100, 2, true), 1, 0, 0, tex(256, 256, 1, true), 0, &b52);    // 52x52 box into the 50x50 level
  show(tex(100, 100, 2, true), 1, 48, 48, tex(256, 256, 1, true), 0, &b4);   // the last block of that level
  show(tex(100, 100, 2, true), 1, 48, 48, tex(256, 256, 1, true), 0, &b8);   // one block too far: still refused
  show(tex(256, 256, 9, true), 0, 0, 0, tex(4, 4, 1, true), 0, nullptr);     // ordinary
  show(tex(256, 256, 9, false), 7, 0, 0, tex(4, 4, 1, false), 0, nullptr);   // not compressed: still refused
}
'''
r, out = run(MAIN)
want = ['2x2', '1x1', '50x50', '2x2', 'dropped', '4x4', 'dropped']
for g, x, label in zip(out.split('\n'), want, ['4x4 texture into a 2x2 level', '4x4 box into a 1x1 level', '52x52 box into a 50x50 level', 'last block of a 50x50 level', 'a box past the last block', 'ordinary copy', 'uncompressed overflow']):
    check(g == x, f'{label}: {g} (wanted {x})')
r, out = run(MAIN, {'MADEIRA_DXMT_BC_COPY_CLAMP': '0'})
check(out.split('\n')[:4] == ['dropped'] * 4, 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
