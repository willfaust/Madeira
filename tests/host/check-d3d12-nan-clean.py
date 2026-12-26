#!/usr/bin/env python3
"""nan-clean: the real mad_dxil_typed_uavs (which UAVs a compute shader declares) and the real helper kernels from
mad_kernels.metal, compiled as C++ with stand-ins for Metal's types and run, plus the wiring between the two files.
The Metal compiler itself is not run here."""
import os, re, subprocess, sys, tempfile
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
src = open(os.path.join(ROOT, 'madeira-d3d12/src/pe/madeira_d3d12.c'), encoding='utf-8').read()
metal = open(os.path.join(ROOT, 'madeira-d3d12/src/pe/mad_kernels.metal'), encoding='utf-8').read()

i = src.index('static UINT64 mad_dxil_typed_uavs('); parser = src[i:src.index('\n}\n', i) + 3].replace('= bc;', '= (const unsigned char *)bc;')
block = metal[metal.index('#ifndef MAD_NO_NAN_CLEAN'):]; block = block[:block.index('#endif') + 6] + '\n'

# Wiring: both kernels exist, the counters and the centre columns fit the buffer, both dispatch kinds are followed by it.
for k in re.findall(r'mad_nc_kernel\(d, "(\w+)"\)', src): assert f'kernel void {k}(' in block, k
slots = int(re.search(r'#define MAD_NC_SLOTS (\d+)u', src).group(1))
size = int(re.search(r'g_nc_buf = mad_capbuf_alloc\(d, (\d+), &cpu\)', src).group(1))
assert '#define MAD_NC_PROBE(slot) (64 + (slot) * 24)' in src and 64 + slots * 24 <= size // 4 and slots <= 64
assert 'c->kind == MC_DISPATCH || c->kind == MC_DISPATCH_INDIRECT)) mad_nc_after(&e);' in src
assert 'p->cs_uavt = mad_dxil_typed_uavs(desc->CS.pShaderBytecode, desc->CS.BytecodeLength);' in src
assert 'mad_cfg_str_pe("nan-clean"' in src

for a, b in ((r'\[\[[^\]]*(?:\(\d+\))?\]\]', ''), (r'texture3d<float, access::\w+>', 'Tex &'), (r'texture2d_array<float, access::\w+>', 'Tex &'),
             (r'\bconstant uint4 &', 'const uint4 &'), (r'\bdevice ', ''), (r'\bkernel ', 'static '), (r'uint3\(g\.xy, z - 1\)', 'at(g, z - 1)')):
    block = re.sub(a, b, block)
CPP = r'''
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>
typedef unsigned uint; typedef uint32_t UINT32; typedef uint64_t UINT64; typedef size_t SIZE_T;
typedef float float4 __attribute__((ext_vector_type(4))); typedef uint uint4 __attribute__((ext_vector_type(4)));
typedef uint uint3 __attribute__((ext_vector_type(3))); typedef uint uint2 __attribute__((ext_vector_type(2)));
typedef int bool4 __attribute__((ext_vector_type(4))); typedef int int3 __attribute__((ext_vector_type(3)));
typedef uint atomic_uint;
enum { memory_order_relaxed };
static void atomic_fetch_add_explicit(uint *p, uint v, int) { *p += v; }
static bool any(bool4 b) { return b.x || b.y || b.z || b.w; }
static bool any(int3 b) { return b.x || b.y || b.z; }
template <class T> static T as_type(float4 v) { T r; memcpy(&r, &v, sizeof r); return r; }
static float4 select(float4 a, float4 b, bool4 c) { for (int i = 0; i < 4; i++) if (c[i]) a[i] = b[i]; return a; }
static uint3 at(uint3 g, uint z) { g.z = z; return g; }
struct Tex { uint w, h, d; std::vector<float4> t; uint writes = 0;
  Tex(uint a, uint b, uint c) : w(a), h(b), d(c), t(a * b * c, float4{1, 2, 3, 4}) {}
  float4 &px(uint x, uint y, uint z) { return t[(z * h + y) * w + x]; }
  float4 read(uint3 g) { return px(g.x, g.y, g.z); } float4 read(uint2 g, uint z) { return px(g.x, g.y, z); }
  void write(float4 v, uint3 g) { px(g.x, g.y, g.z) = v; writes++; } void write(float4 v, uint2 g, uint z) { px(g.x, g.y, z) = v; writes++; } };
''' + block + parser + r'''
#define T(x) do { if (!(x)) { printf("FAIL %s\n", #x); return 1; } } while (0)
typedef void (*K)(Tex &, Tex &, const uint4 &, uint *, uint *, uint3);
static void run(K k, Tex &t, uint slot, uint tex, uint *b, bool back) {   /* whole threadgroups, so threads outside the texture run too */
  uint4 p = {t.w, t.h, t.d, slot | tex << 8}; uint n = (t.d + 3) / 4 * 4;
  for (uint i = 0; i < n; i++) for (uint y = 0; y < t.h + 3; y++) for (uint x = 0; x < t.w + 3; x++) k(t, t, p, b, b, uint3{x, y, back ? n - 1 - i : i});
}
static bool same(float4 a, float4 b) { return a.x == b.x && a.y == b.y && a.z == b.z && a.w == b.w; }
static void put(std::vector<unsigned char> &v, uint32_t x) { unsigned char c[4]; memcpy(c, &x, 4); v.insert(v.end(), c, c + 4); }
int main() {
  float4 good = {1, 2, 3, 4}, zero = {0, 0, 0, 0}; const float nan = std::nanf(""), inf = INFINITY; float f;
  for (int back = 0; back < 2; back++) {   /* either thread order gives the same picture */
    Tex t(6, 4, 7); uint b[1024] = {}; t.px(3, 2, 2) = float4{5, 6, 7, 8};
    for (uint z = 3; z < 7; z++) t.px(3, 2, z) = float4{nan, 1, 1, 1};   /* black from a depth on: takes the last good one */
    t.px(1, 1, 0) = float4{1, -inf, 3, 4}; t.px(1, 1, 1) = float4{nan, nan, nan, nan};
    run(mad_nan_clean_3d, t, 5, 1, b, back);
    for (uint z = 2; z < 7; z++) T(same(t.px(3, 2, z), (float4{5, 6, 7, 8})));
    T(same(t.px(1, 1, 0), (float4{1, 0, 3, 4}))); T(same(t.px(0, 0, 0), good));
    T(b[5] == 6 && t.writes == 6);
    if (!back) T(same(t.px(1, 1, 1), (float4{1, 0, 3, 4})) || same(t.px(1, 1, 1), zero));
    memcpy(&f, &b[64 + 5 * 24 + 12 + 8], 4); T(f != f);            /* the back of the centre column, as the game wrote it */
    memcpy(&f, &b[64 + 5 * 24 + 12 + 3], 4); T(f == 4);            /* its front */
    for (uint i = 0; i < 1024; i++) T(i == 5 || (i >= 64 + 5 * 24 + 12 && i < 64 + 6 * 24) || !b[i]);
  }
  { Tex t(5, 5, 1); uint b[1024] = {}; t.px(4, 4, 0) = float4{1, 2, inf, 4}; run(mad_nan_clean_2d, t, 31, 3, b, false);
    T(same(t.px(4, 4, 0), (float4{1, 2, 0, 4})) && b[31] == 1 && t.writes == 1); for (uint i = 32; i < 1024; i++) T(!b[i]); }
  { Tex t(4, 4, 4); uint b[1024] = {}; run(mad_nan_clean_3d, t, 0, 0, b, false); T(!t.writes && !b[0]); }   /* nothing bad, nothing written */
  std::vector<unsigned char> c, part;   /* a container: PSV0 with u1..u2 typed, u4 raw, u5 typed in space 1, t3, unbounded from u40 */
  uint32_t rec[][4] = {{6, 0, 1, 2}, {7, 0, 4, 4}, {6, 1, 5, 5}, {3, 0, 3, 3}, {6, 0, 40, 0xffffffffu}};
  put(part, 24); part.resize(4 + 24, 0); put(part, 5); put(part, 24); for (auto &r : rec) { for (uint32_t x : r) put(part, x); put(part, 0); put(part, 0); }
  c.insert(c.end(), {'D', 'X', 'B', 'C'}); c.resize(28, 0); put(c, 1); put(c, 36); c.insert(c.end(), {'P', 'S', 'V', '0'}); put(c, (uint32_t)part.size());
  c.insert(c.end(), part.begin(), part.end());
  T(mad_dxil_typed_uavs(c.data(), c.size()) == (6ull | ~0ull << 40));
  for (size_t n = 0; n < c.size(); n++) T(mad_dxil_typed_uavs(std::vector<unsigned char>(c.begin(), c.begin() + n).data(), n) == 0);   /* cut short: nothing */
  T(mad_dxil_typed_uavs(nullptr, 0) == 0);
  puts("PASS"); return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    open(d + '/t.cpp', 'w').write(CPP)
    r = subprocess.run(['clang++', '-std=c++17', '-O1', '-g', '-fsanitize=undefined', '-fsanitize-trap=undefined', '-w', d + '/t.cpp', '-o', d + '/t'], capture_output=True, text=True)
    if r.returncode: sys.exit('compile failed:\n' + r.stderr[:4000])
    r = subprocess.run([d + '/t'], capture_output=True, text=True)
    print((r.stdout + r.stderr[-1500:]).strip()); sys.exit(r.returncode)
