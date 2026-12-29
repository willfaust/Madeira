#!/usr/bin/env python3
"""small-buffers: the real Buffer and DynamicBuffer (dxmt_buffer.cpp, dxmt_dynamic.cpp) with a level full of small constant
buffers, most written once, and one buffer written for every draw. On: far less memory for the same contents, and what a
draw reads is never overwritten before the GPU is done with it, nor written outside its Metal buffer. Off: as before."""
import os, pathlib, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
src = dxmt_patched.root() / 'dxmt/src/dxmt'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


STUBS = {
    'Metal.hpp': r'''
#pragma once
#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <vector>
#include "util_likely.hpp"
#include "winemetal.h"
#define DXMT_PAGE_SIZE 4096
inline WMTTextureUsage &operator|=(WMTTextureUsage &a, int b) { return a = WMTTextureUsage(a | b); }
inline WMTResourceOptions &operator|=(WMTResourceOptions &a, int b) { return a = WMTResourceOptions(a | b); }
inline uint64_t metal_live = 0, metal_made = 0, metal_bad = 0;
struct Block { uint8_t *at; uint64_t n; Block(uint64_t n) : at((uint8_t *)malloc(n + 4096)), n(n) { memset(at + n, 0xEE, 4096); metal_live += n; metal_made++; }
  ~Block() { for (int i = 0; i < 4096; i++) if (at[n + i] != 0xEE) { metal_bad++; break; } metal_live -= n; free(at); } };
namespace WMT {
struct Texture {}; struct Heap { uint64_t handle = 0; struct Buffer newBuffer(WMTBufferInfo &, uint64_t); };
struct Buffer { std::shared_ptr<Block> b; void updateContents(uint64_t o, const void *d, uint64_t n) { memcpy(b->at + o, d, n); }
  Texture newTexture(WMTTextureInfo &, uint64_t, uint64_t) { return {}; } };
inline Buffer Heap::newBuffer(WMTBufferInfo &, uint64_t) { return {}; }
template <class T> struct Reference : T { Reference() = default; Reference(T t) : T(t) {} };
struct Device { uint64_t handle = 0; uint64_t currentAllocatedSize() { return metal_live; }
  Buffer newBuffer(WMTBufferInfo &i) { Buffer r{std::make_shared<Block>(i.length)}; i.memory.set(r.b->at); return r; } };
}
inline uint32_t MTLGetTexelSize(WMTPixelFormat) { return 4; }
inline bool RG32AtomicSupported(WMT::Device) { return false; }
#define DXMT_RESOURCE_RESIDENCY_STATE int
namespace dxmt { template <class T> T align(T a, uint32_t n) { return (a + n - 1) & ~T(n - 1); } }
''',
    'dxmt_deptrack.hpp': '#pragma once\nnamespace dxmt { struct GenericAccessTracker { char x[40]; }; struct EncoderDepKey {}; }',
    'dxmt_allocation.hpp': '''#pragma once
#include <atomic>
namespace dxmt { struct Allocation { std::atomic<int> r{0}; void incRef() { r++; } void decRef() { if (!--r) free(); } virtual void free() = 0; virtual ~Allocation() = default; }; }''',
    'rc/util_rc_ptr.hpp': '''#pragma once
#include <utility>
namespace dxmt { template <class T> struct Rc { T *p = nullptr; Rc() = default; Rc(T *q) : p(q) { if (p) p->incRef(); } Rc(const Rc &o) : Rc(o.p) {} Rc(Rc &&o) : p(o.p) { o.p = nullptr; }
  Rc &operator=(Rc o) { std::swap(p, o.p); return *this; } ~Rc() { if (p) p->decRef(); } T *ptr() const { return p; } T *operator->() const { return p; } }; }''',
    'thread.hpp': '#pragma once\n#include <mutex>\nnamespace dxmt { using mutex = std::mutex; }',
    'util_svector.hpp': '#pragma once\n#include <vector>\nnamespace dxmt { template <class T, int> using small_vector = std::vector<T>; }',
    'util_likely.hpp': '#pragma once\n#define likely(x) (x)\n#define unlikely(x) (x)',
    'wsi_platform.hpp': '#pragma once\n#include <cstdlib>\nnamespace wsi { inline void *aligned_malloc(size_t n, size_t a) { return std::aligned_alloc(a, (n + a - 1) / a * a); } inline void aligned_free(void *p) { free(p); } }\nnamespace dxmt { namespace wsi = ::wsi; }',
    'dxmt_texture.hpp': r'''
#pragma once
#include "dxmt_buffer.hpp"
namespace dxmt { enum class TextureAllocationFlag {};
struct TextureAllocation { int refs = 0; void *mappedMemory = nullptr; void incRef() { refs++; } void decRef() { if (!--refs) delete this; } };
struct Texture { Rc<TextureAllocation> current() { return {}; } Rc<TextureAllocation> allocate(Flags<TextureAllocationFlag>) { return new TextureAllocation; } }; }''',
    'util_env.hpp': '#pragma once\n#include <cstdlib>\n#include <string>\nnamespace dxmt::env { inline std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } }',
    'log/log.hpp': '#pragma once\n#include <iostream>\ntemplate <class... A> void ERR(A &&...a) { (std::cerr << ... << a) << "\\n"; }',
    **{n: '#pragma once\n' for n in ('dxmt_residency.hpp', 'dxmt_format.hpp', 'util_math.hpp')},
}
MAIN = r'''
#include "dxmt_dynamic.hpp"
#include "dxmt_mem_census.hpp"
#include <cstdio>
#include <deque>
using namespace dxmt;
struct Dyn { Rc<Buffer> b; Rc<DynamicBuffer> d; uint32_t len; uint32_t tag = 0; };
struct Draw { Rc<BufferAllocation> a; uint8_t *p; uint32_t len; uint8_t v; uint64_t frame; };
int main(int argc, char **argv) {
  const int objects = atoi(argv[1]); Flags<BufferAllocationFlag> f;
  f.set(BufferAllocationFlag::CpuWriteCombined); f.set(BufferAllocationFlag::SuballocateFromOnePage);
  if (argc > 2) f.set(BufferAllocationFlag::CpuPlaced);
  std::deque<Draw> gpu; uint64_t wrong = 0, done = 0; uint32_t tag = 0;
  auto make = [&](uint32_t len) { Dyn x{new Buffer(len, WMT::Device{1}), {}, len}; x.b->rename(x.b->allocate(f, "t")); x.d = new DynamicBuffer(x.b.ptr(), f); return x; };
  auto write = [&](Dyn &x, uint64_t frame) {   /* Map(WRITE_DISCARD) of the immediate context, then a draw that reads it */
    Rc<BufferAllocation> a; uint32_t s = x.d->nextSuballocation();
    if (s) a = x.d->immediateName(); else { a = x.d->allocate(done); x.d->updateImmediateName(frame, Rc<BufferAllocation>(a), 0, false); }
    auto *p = (uint8_t *)a->mappedMemory(s); const uint8_t v = ++tag * 37; memset(p, v, x.len); gpu.push_back({a, p, x.len, v, frame});
  };
  std::vector<Dyn> level; uint64_t frame = 1;
  for (int i = 0; i < objects; i++) { level.push_back(make(64 + (i * 16) % 600)); write(level.back(), frame); }
  printf("%.1f ", metal_live / 1048576.0);
  Dyn busy = make(256), some = make(1024); const uint64_t before = metal_made; uint64_t draws = 0;
  for (frame = 2; frame < 60; frame++) {
    done = frame > 4 ? frame - 4 : 0;
    while (!gpu.empty() && gpu.front().frame <= done) { auto &g = gpu.front(); for (uint32_t k = 0; k < g.len; k++) if (g.p[k] != g.v) { wrong++; break; } gpu.pop_front(); }
    for (int i = 0; i < 2000; i++, draws++) write(busy, frame);
    for (int i = 0; i < 3; i++) write(some, frame);
    write(level[frame], frame);
  }
  gpu.clear(); printf("%llu %.3f ", (unsigned long long)wrong, double(metal_made - before) / draws);
  level.clear(); busy = {}; some = {};
  printf("%llu %.1f\n", (unsigned long long)metal_bad, metal_live / 1048576.0);
}'''

cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    sys.exit('SKIP: no C++ compiler')
with tempfile.TemporaryDirectory() as t:
    t = pathlib.Path(t)
    for n, body in STUBS.items():
        (t / n).parent.mkdir(exist_ok=True)
        (t / n).write_text(body)
    for n in ('dxmt_buffer.cpp', 'dxmt_buffer.hpp', 'dxmt_dynamic.cpp', 'dxmt_dynamic.hpp', 'dxmt_mem_census.hpp', 'dxmt_mem_census.cpp'):
        shutil.copy(src / n, t / n)
    b = t / 'dxmt_buffer.cpp'   # uint64_t is another type than unsigned long long on the host
    b.write_text(b.read_text(encoding='utf-8').replace('std::max(info_.length, 256ull)', 'std::max<uint64_t>(info_.length, 256)'), encoding='utf-8')
    for n in ('util_flags.hpp', 'util_madeira_switch.hpp'):
        shutil.copy(src.parent / 'util' / n, t / n)
    (t / 'main.cpp').write_text(MAIN)
    r = subprocess.run([cxx, '-std=c++20', '-w', '-O1', f'-I{t}', f'-I{src.parent}/winemetal', *(str(t / f) for f in ('dxmt_buffer.cpp', 'dxmt_dynamic.cpp', 'dxmt_mem_census.cpp', 'main.cpp')),
                        '-o', str(t / 'm'), '-pthread'], capture_output=True, text=True)
    if r.returncode:
        sys.exit(r.stderr[:3000] + '\nFAIL: dxmt_buffer.cpp and dxmt_dynamic.cpp build on the host')

    def run(objects, *args, **env):
        base = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_SMALL_BUFFERS'}
        p = subprocess.run([str(t / 'm'), str(objects), *args], env={**base, **env}, capture_output=True, text=True, timeout=60)
        v = [float(x) for x in p.stdout.split()]
        print('      ', objects, 'objects', *args, env or 'default', '-> level MB, draws that read wrong bytes, Metal buffers made per draw, writes outside, MB left:', *v)
        if len(v) != 5:
            sys.exit('FAIL: the test program ended early: ' + p.stderr[-500:])
        return v, p.stderr

    on, on_log = run(30000, MADEIRA_DXMT_SMALL_BUFFERS='1')
    off, off_log = run(30000)
    check(on[1] == off[1] == 0, 'a draw reads what was written for it')
    check(on[3] == off[3] == 0, 'nothing is written outside a Metal buffer')
    check(on[4] == off[4] == 0, 'everything is freed')
    check(off[0] > 110 and on[0] < off[0] / 4, 'a level of small buffers takes less than a quarter (off: a page each)')
    check(on[2] <= off[2] + 0.005, 'a buffer written for every draw makes no more Metal buffers than before')
    sign = '[off-fix] the game holds more than 96 MB of small Direct3D buffers'
    check(off_log.count(sign) == 1 and sign not in on_log, 'off, the log says once that the switch would help')
    check(sign not in run(3000)[1], 'and says nothing for a small level')
    placed, _ = run(3000, 'placed', MADEIRA_DXMT_SMALL_BUFFERS='1')
    check(placed[0] == run(3000, 'placed')[0][0], 'memory of our own (32-bit games) stays whole pages')
sys.exit(1 if failures else 0)
