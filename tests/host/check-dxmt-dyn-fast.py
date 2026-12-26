#!/usr/bin/env python3
"""dyn-fast: the real DynamicBuffer (dxmt_dynamic.cpp/.hpp) under the load Euro Truck Simulator 2 logs show: one 4 KB
constant buffer renamed 1,200 times a frame, the GPU three frames behind.
On: names are reused and the retired ones are not counted on every rename. In every mode a name the GPU may still read is
never handed out."""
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
    'dxmt_buffer.hpp': r'''
#pragma once
#include <atomic>
#include <cstdint>
#include <mutex>
#include <utility>
namespace dxmt {
using mutex = std::mutex;
template <class T> struct Flags {};
enum class BufferAllocationFlag {};
inline uint64_t reads = 0, made = 0, freed = 0, live_bytes = 0, peak_bytes = 0;
struct Counted { uint64_t v; operator uint64_t() const { ++reads; return v; } };
template <class T> struct Rc {
  T *p = nullptr;
  Rc() = default; Rc(T *q) : p(q) { if (p) p->refs++; }
  Rc(const Rc &o) : Rc(o.p) {} Rc(Rc &&o) : p(o.p) { o.p = nullptr; }
  Rc &operator=(Rc o) { std::swap(p, o.p); return *this; }
  ~Rc() { if (p && !--p->refs) delete p; }
  T *ptr() const { return p; } T *operator->() const { return p; }
};
struct BufferAllocation {
  int refs = 0; Counted census_bytes_; uint64_t busy_until = 0;
  BufferAllocation(uint64_t n) : census_bytes_{n} { made++; live_bytes += n; if (live_bytes > peak_bytes) peak_bytes = live_bytes; }
  ~BufferAllocation() { freed++; live_bytes -= census_bytes_.v; }
  void *mappedMemory(uint32_t) { return nullptr; } bool hasSuballocatoin(uint32_t) { return false; }
};
struct Buffer {
  uint64_t n; Rc<BufferAllocation> cur;
  Buffer(uint64_t n) : n(n), cur(new BufferAllocation(n)) {}
  uint64_t length() { return n; } Rc<BufferAllocation> current() { return cur; }
  Rc<BufferAllocation> allocate(Flags<BufferAllocationFlag>, const char *) { return new BufferAllocation(n); }
};
}''',
    'dxmt_texture.hpp': r'''
#pragma once
#include "dxmt_buffer.hpp"
namespace dxmt { enum class TextureAllocationFlag {};
struct TextureAllocation { int refs = 0; void *mappedMemory = nullptr; };
struct Texture { Rc<TextureAllocation> current() { return {}; } Rc<TextureAllocation> allocate(Flags<TextureAllocationFlag>) { return new TextureAllocation; } }; }''',
    'util_env.hpp': '''#pragma once
#include <cstdlib>
#include <string>
namespace dxmt::env { inline std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } }''',
    'log/log.hpp': '#pragma once\ntemplate <class... A> void ERR(A &&...) {}',
}
MAIN = r'''
#include "dxmt_dynamic.hpp"
#include <cstdio>
#include <memory>
#include <vector>
using namespace dxmt;
int main(int argc, char **argv) {
  const uint64_t len = atoll(argv[1]); const int buffers = atoi(argv[2]), renames = atoi(argv[3]), frames = 60;
  std::vector<std::unique_ptr<Buffer>> b; std::vector<std::unique_ptr<DynamicBuffer>> d;
  for (int i = 0; i < buffers; i++) { b.push_back(std::make_unique<Buffer>(len)); d.push_back(std::make_unique<DynamicBuffer>(b.back().get(), Flags<BufferAllocationFlag>{})); }
  uint64_t early = 0, handed = 0, warm_made = 0;
  for (uint64_t f = 1; f <= frames; f++) {
    const uint64_t done = f > 3 ? f - 3 : 0;
    if (f == 20) { warm_made = made; reads = 0; }
    for (int r = 0; r < renames; r++) for (auto &x : d) {
      auto n = x->allocate(done);
      if (n->busy_until > done) early++;
      handed++;
      x->immediateName()->busy_until = f;          // the draws recorded so far this frame read the old name
      x->updateImmediateName(f, std::move(n), 0, false);
    }
  }
  const double calls = double(renames) * buffers * (frames - 19);
  printf("%llu %.3f %.2f %.1f\n", (unsigned long long)early, (made - warm_made) / calls, reads / calls, peak_bytes / 1048576.0);
}'''

cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler'); sys.exit(0)
with tempfile.TemporaryDirectory() as t:
    t = pathlib.Path(t); (t / 'log').mkdir()
    for n, body in STUBS.items(): (t / n).write_text(body)
    for n in ('dxmt_dynamic.cpp', 'dxmt_dynamic.hpp', 'dxmt_mem_census.hpp'): shutil.copy(src / n, t / n)
    (t / 'main.cpp').write_text(MAIN + r'''
#include "dxmt_mem_census.hpp"
''')
    names = (src / 'dxmt_mem_census.cpp').read_text()
    defs = '\n'.join(l for l in names.split('\n') if l.startswith(('DynStat ', 'MemCensus ', 'LiveCount ', 'LiveCounter ', 'std::atomic<')) and l.rstrip().endswith(';'))
    (t / 'census.cpp').write_text('#include "dxmt_mem_census.hpp"\nnamespace dxmt {\n' + defs + '\nvoid mem_census_report(const char *) {}\n}\n')
    r = subprocess.run([cxx, '-std=c++20', '-w', '-O2', f'-I{t}', f'-I{src.parent}/winemetal', *(str(t / f) for f in ('dxmt_dynamic.cpp', 'census.cpp', 'main.cpp')),
                        '-o', str(t / 'm'), '-pthread'], capture_output=True, text=True)
    if r.returncode:
        print(r.stderr[-3000:]); check(False, 'dxmt_dynamic.cpp builds on the host'); sys.exit(1)

    def run(length, buffers, renames, **env):
        out = subprocess.run([str(t / 'm'), str(length), str(buffers), str(renames)], env={**os.environ, **env}, capture_output=True, text=True, timeout=60).stdout.split()
        print('      ', length, 'bytes x', buffers, 'buffers x', renames, env or 'default', '-> early, new per rename, entries read per rename, peak MB:', *out)
        return [float(x) for x in out]

    on = run(4096, 1, 1200); off = run(4096, 1, 1200, MADEIRA_DXMT_DYN_FAST='0')
    check(on[0] == 0 and off[0] == 0, 'a name the GPU may still read is never handed out')
    check(on[1] < 0.02 and off[1] > 0.9, 'names are reused (off: nearly every rename makes a new Metal buffer)')
    check(on[2] < 10 and off[2] > 1000, 'retired names are not counted on every rename (off: they are)')
    check(on[3] < off[3] + 8, 'one busy buffer keeps at most a few MB more')
    big = run(1 << 20, 4, 100); big_off = run(1 << 20, 4, 100, MADEIRA_DXMT_DYN_FAST='0')
    check(big[0] == 0 and big[3] <= big_off[3] + 1, 'big buffers keep what they kept before (the 64)')
    many = run(4096, 40, 600); many_off = run(4096, 40, 600, MADEIRA_DXMT_DYN_FAST='0')
    check(many[0] == 0 and many[3] <= many_off[3] + 48, 'all buffers together stay inside the 48 MB budget')
    small = run(256, 1, 20); small_off = run(256, 1, 20, MADEIRA_DXMT_DYN_FAST='0')
    check(small[:2] == small_off[:2], 'a buffer renamed a few times a frame behaves as before')
    cap = run(1 << 20, 1, 50, MADEIRA_DXMT_DYN_KEEP_MB='8')
    check(cap[0] == 0 and cap[3] <= big_off[3], 'MADEIRA_DXMT_DYN_KEEP_MB still caps big buffers')
    keep = run(4096, 1, 1200, DXMT_DYN_KEEP='4096', DXMT_DYN_KEEP_KB='16384')
    check(keep[0] == 0 and keep[1] < 0.02 and keep[2] < 10, 'the older DXMT_DYN_KEEP lines (the per-game rows) do the same for a d3d11.dll without this fix')
sys.exit(1 if failures else 0)
