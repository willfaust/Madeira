#!/usr/bin/env python3
"""dxmt-clear3d-once: runs DXMT's real ClearUAV class (dxmt/src/dxmt/dxmt_command_clear.hpp) with the real clear
kernels (dxmt_command.metal, compiled as C++) on a small volume and counts the texel writes. Run from anywhere."""
import os, pathlib, re, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
root = dxmt_patched.root()
src = root / 'dxmt/src/dxmt'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


hpp = (src / 'dxmt_command_clear.hpp').read_text(encoding='utf-8')
metal = (src / 'dxmt_command.metal').read_text(encoding='utf-8')
cls = hpp[hpp.index('namespace dxmt {'):hpp.index('template <typename Context> class ClearRTV')] + '}\n'
kernels = metal[metal.index('struct DXMTClearFloatMetadata'):metal.index('[[kernel]] void cs_clear_tbuffer_float')]
kernels = re.sub(r'\[\[.*?\]\]', '', kernels).replace('constant ', 'const ')

PRE = r'''
#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
using uint = uint32_t;
struct uint2 { uint x, y; };
struct uint3 { uint x, y, z; uint2 xy() const { return {x, y}; } };
static uint2 operator+(uint2 a, uint2 b) { return {a.x + b.x, a.y + b.y}; }
struct float4 { float v[4]; };
struct uint4 { uint v[4]; };
enum class access { write };
static uint W = 8, H = 4, D = 16;
static std::vector<int> hits;
template <typename T, access A> struct texture2d { template <typename V> void write(V, uint2 p) { hits[p.y * W + p.x]++; } };
template <typename T, access A> struct texture2d_array { template <typename V> void write(V, uint2 p, uint z) { hits[(z * H + p.y) * W + p.x]++; } };
template <typename T, access A> struct texture3d {
  uint get_depth() { return D; }
  template <typename V> void write(V, uint3 p) { hits[(p.z * H + p.y) * W + p.x]++; }
};
'''
MID = r'''
enum WMTTextureType { WMTTextureType2D, WMTTextureType1DArray, WMTTextureType2DArray, WMTTextureType3D, WMTTextureTypeCube,
  WMTTextureTypeCubeArray, WMTTextureType2DMultisample, WMTTextureType2DMultisampleArray };
enum WMTPixelFormat { %s };
namespace WMT { struct Device {}; struct ComputePipelineState {}; template <typename T> struct Reference { std::string n; }; }
struct WMTSize { uint32_t width, height, depth; };
namespace dxmt {
namespace env { std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } }
enum class ResourceAccess { Write };
typedef uint64_t TextureViewKey; typedef uint64_t BufferViewKey;
struct BufferViewDescriptor { WMTPixelFormat format; };
WMTPixelFormat MTLGetUnsignedIntegerFormat(WMTPixelFormat f) { return f; }
template <typename T> struct Rc { T *p = nullptr; Rc() {} Rc(T *q) : p(q) {} T *operator->() const { return p; } operator bool() const { return p; } };
struct Texture {
  WMTTextureType type;
  WMTTextureType textureType(TextureViewKey) { return type; }
  uint32_t arrayLength(TextureViewKey) { return type == WMTTextureType2DArray ? D : 1; }
  uint32_t depth(TextureViewKey) { return type == WMTTextureType3D ? D : 1; }
  WMTPixelFormat pixelFormat(TextureViewKey) { return WMTPixelFormatRGBA8Uint; }
  TextureViewKey checkViewUseFormat(TextureViewKey k, WMTPixelFormat) { return k; }
};
struct Sub { uint32_t suballocation_texel; };
struct BufAlloc { uint32_t currentSuballocationOffset(uint32_t = 0) { return 0; } };
struct Buffer { Sub s; BufAlloc a; Sub &view_(uint64_t) { return s; } BufAlloc *current() { return &a; }
  WMTPixelFormat pixelFormat(uint64_t) { return WMTPixelFormatRGBA8Uint; } uint64_t createView(BufferViewDescriptor) { return 1; } };
struct Ctx {};
template <typename C> struct SimpleCommandContext {
  std::string pso; char bytes[256];
  SimpleCommandContext(C &) {}
  WMT::Reference<WMT::ComputePipelineState> getComputePipeline(const char *n) { return {n}; }
  void startComputePass() {} void endPass() {}
  void setComputePSO(const WMT::Reference<WMT::ComputePipelineState> &p, WMTSize) { pso = p.n; }
  template <typename... A> void setComputeTexture(A &&...) {}
  template <typename... A> void setComputeTexelBuffer(A &&...) {}
  template <typename... A> void setComputeBuffer(A &&...) {}
  void *setComputeBytes(int, size_t) { return bytes; }
  void dispatch(WMTSize s) {
    for (uint z = 0; z < s.depth; z++) for (uint y = 0; y < s.height; y++) for (uint x = 0; x < s.width; x++) {
#define F(k, T, p) if (pso == #k) { auto &m = *(T *)bytes; k({}, m, p); }
      F(cs_clear_texture2d_float, DXMTClearFloatMetadata, (uint2{x, y})) F(cs_clear_texture2d_uint, DXMTClearUintMetadata, (uint2{x, y}))
      F(cs_clear_texture2d_array_float, DXMTClearFloatMetadata, (uint3{x, y, z})) F(cs_clear_texture2d_array_uint, DXMTClearUintMetadata, (uint3{x, y, z}))
      F(cs_clear_texture3d_float, DXMTClearFloatMetadata, (uint2{x, y})) F(cs_clear_texture3d_uint, DXMTClearUintMetadata, (uint2{x, y}))
    }
  }
};
}
'''
MAIN = r'''
using namespace dxmt;
int main() {
  Ctx c; WMT::Device d; ClearUAV<Ctx> clear(d, c);
  WMTTextureType types[] = {WMTTextureType3D, WMTTextureType2DArray, WMTTextureType2D};
  const char *names[] = {"3d", "array", "2d"};
  for (int i = 0; i < 3; i++) for (int u = 0; u < 2; u++) {
    Texture t{types[i]};
    uint layers = i == 2 ? 1 : D;
    hits.assign(W * H * D, 0);
    if (u) clear.begin(std::array<uint32_t, 4>{1, 2, 3, 4}, &t, 1); else clear.begin(std::array<float, 4>{1, 2, 3, 4}, &t, 1);
    clear.clear(0, 0, W, H); clear.end();
    long total = 0, missed = 0;
    for (uint k = 0; k < W * H * layers; k++) { total += hits[k]; missed += !hits[k]; }
    printf("%s_%s %ld %ld %u\n", names[i], u ? "uint" : "float", total, missed, W * H * layers);
  }
}
'''
cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler')
    sys.exit(0)
formats = ', '.join(sorted(set(re.findall(r'WMTPixelFormat[A-Z]\w+', cls))))
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 'm.cpp').write_text(PRE + kernels.replace('pos.xy', 'pos.xy()') + MID % formats + cls + MAIN)
    r = subprocess.run([cxx, '-std=c++20', '-w', '-O1', str(d / 'm.cpp'), '-o', str(d / 'm')], capture_output=True, text=True)
    if r.returncode:
        print('FAIL: does not compile\n' + r.stderr[-3000:])
        sys.exit(1)
    for value in (None, '0'):
        e = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_CLEAR3D_ONCE'}
        if value is not None:
            e['MADEIRA_DXMT_CLEAR3D_ONCE'] = value
        for line in subprocess.run([str(d / 'm')], env=e, capture_output=True, text=True, check=True).stdout.splitlines():
            name, total, missed, texels = line.split()
            what = f'switch {value or "unset"}, {name}: {total} writes for {texels} texels, {missed} missed'
            if value is None or not name.startswith('3d'):
                check(total == texels and missed == '0', what)
            else:
                check(int(total) == 16 * int(texels) and missed == '0', what + ' (the old way)')
print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
