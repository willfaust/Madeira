#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Copyright 2026 thebcd69 (BCD). BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
# From BCD's tests/host/check-dxmt-d9-vb-range.py (BCD 0.1.1014); written again for Madeira's patch by MrBouza with Claude,
# 2026-12-22. The fixture follows tests/host/check-d3d9-index-range.py (Copyright 2026 ft7t8drgwf-wq, GPL-3.0-or-later).
"""Non-indexed Direct3D 9 draws store only the vertex bytes they read, with env.DXMT_D9_VB_RANGE = 1
(build/dxmt-patches/0027-d3d9-vertex-range-per-draw.patch, from BCD; off by default).

Checks the patch's text, that every dxmt patch applies in order, and then compiles, out of the patched source, against fakes:
- d3d9_vb_range.hpp as it is (which streams a draw can trust with a range, and the range): the Resident Evil 4 pattern,
  clipping, and every case that keeps the whole copy (instancing, a stride of 0, one buffer on two streams, an element past
  the stride, of an unknown type or method, a stream no element reads, a range outside the buffer, a bad declaration);
- MTLD3D9VertexBuffer's refreshRange, renameBeforeStore, refreshWholeMirror and Lock / Unlock bookkeeping, in random lock /
  write / draw sequences that mix range draws with whole-buffer draws (indexed draws keep the whole copy) and in which the GPU
  runs every recorded draw only at the end: each draw must then read exactly the bytes the mirror held when it was recorded,
  as long as the application keeps NOOVERWRITE's promise; plus the 210-locks-a-frame pattern, which must store only the
  bytes drawn and rename nothing;
- with the switch off, BuildDrawCapture refreshes every vertex buffer whole, as before.
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
patches = root / 'build/dxmt-patches'
patch_path = patches / '0027-d3d9-vertex-range-per-draw.patch'
patch = patch_path.read_text(encoding='utf-8')
catalog = (root / 'app/Madeira/ConfigCatalog.generated.swift').read_text(encoding='utf-8')
readme = (patches / 'README.md').read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


files = sorted(l.split(' b/')[-1] for l in patch.splitlines() if l.startswith('diff --git'))
check(files == ['src/d3d9/d3d9_buffer.cpp', 'src/d3d9/d3d9_buffer.hpp', 'src/d3d9/d3d9_device.cpp',
                'src/d3d9/d3d9_device.hpp', 'src/d3d9/d3d9_vb_range.hpp'],
      'touches the d3d9 buffer and device files and adds d3d9_vb_range.hpp')
added = '\n'.join(l[1:] for l in patch.splitlines() if l.startswith('+') and not l.startswith('+++'))
removed = [l[1:] for l in patch.splitlines() if l.startswith('-') and not l.startswith('---')]
check('env::getEnvVar("DXMT_D9_VB_RANGE") == "1"' in added, 'off unless DXMT_D9_VB_RANGE=1')
check('UINT vb_start = 0, UINT vb_count = 0);' in added and 'draw.cap = BuildDrawCapture(0, 0, StartVertex, vertex_count);' in added
      and 'draw.cap = BuildDrawCapture(0, 0, StartVertex, PrimitiveCount + 2);' in added,
      'only DrawPrimitive (and its fan) passes a vertex range; every other draw keeps the whole copy')
check('if (vb_count != 0 && m_vertexDeclaration.ptr() && d9vb::rangeRefreshEnabled()) {' in added
      and 'vb->refreshRange(vb_plan[s].begin, vb_plan[s].end);\n      else\n        vb->refreshWholeMirror();' in added,
      'BuildDrawCapture ranges a stream only when the plan says so')
check(not any('refreshRange' in l or 'IndexBuffer' in l for l in removed), 'the index buffer is not changed')
check('ConfigOption(key: "env.DXMT_D9_VB_RANGE"' in catalog and '0027-d3d9-vertex-range-per-draw.patch' in catalog,
      'catalog lists env.DXMT_D9_VB_RANGE')
check('`0027-d3d9-vertex-range-per-draw.patch`' in readme, 'build/dxmt-patches/README.md lists it')

FIXTURE_HEAD = r'''
#include <algorithm>
#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <random>
#include <string>
#include <vector>
typedef unsigned int UINT;
typedef uint32_t DWORD;
typedef int32_t HRESULT;
#define D3DLOCK_READONLY 0x00000010L
#define D3DLOCK_NOOVERWRITE 0x00001000L
#define D3DLOCK_DISCARD 0x00002000L
#define FAILED(hr) ((HRESULT)(hr) < 0)
#define SUCCEEDED(hr) ((HRESULT)(hr) >= 0)
static const char *g_env = "1";
static int g_warns, g_infos, g_rename_calls, g_rename_failures, g_drains, g_in_place;
static bool g_drain_ok = true, g_gpu_idle;
static uint64_t g_stored, g_store_calls;
namespace env { std::string getEnvVar(const char *) { return g_env; } }
struct Logger {
  static void warn(const std::string &) { ++g_warns; }
  static void info(const std::string &) { ++g_infos; }
};
static bool buffer_lock_updates_dirty(DWORD flags) { return !(flags & D3DLOCK_READONLY); }
struct Name {
  std::vector<uint8_t> bytes;
  void updateContents(uint64_t offset, const void *data, uint64_t length, uint32_t sub) {
    assert(sub == 0 && length > 0 && offset + length <= bytes.size());
    std::memcpy(bytes.data() + offset, data, length);
    g_stored += length;
    ++g_store_calls;
  }
};
struct Dynamic {
  std::vector<std::unique_ptr<Name>> gens;
  Name *immediateName() { return gens.back().get(); }
  uint32_t immediateSuballocation() { return 0; }
};
struct DynamicRef {
  Dynamic d;
  Dynamic *operator->() { return &d; }
  Dynamic *ptr() { return &d; }
};
struct Device {
  uint64_t m_currentCmdSeq = 2;
  std::atomic<uint64_t> m_cachedSignaled{1};
  bool drainForDynamicRename() { ++g_drains; g_gpu_idle = g_drain_ok; return g_drain_ok; }
  void noteRenameInPlace() { assert(g_gpu_idle); ++g_in_place; }
};
// A rename installs a fresh generation that holds none of the mirror's bytes.
static HRESULT renameDynamicBuffer(Device *, Dynamic *dynamic, uint64_t, uint64_t) {
  ++g_rename_calls;
  if (g_rename_failures > 0) { --g_rename_failures; return -1; }
  auto fresh = std::make_unique<Name>();
  fresh->bytes.assign(dynamic->gens.back()->bytes.size(), 0xcd);
  dynamic->gens.push_back(std::move(fresh));
  return 0;
}
namespace dxmt { namespace d9vb { bool rangeRefreshEnabled(); } }
using namespace dxmt;
struct MTLD3D9VertexBuffer {
  Device device;
  Device *m_device = &device;
  DynamicRef m_dynamic;
  void *m_hostPtr = nullptr;
  UINT m_size = 0;
  bool m_dirty = false, m_writeLocked = false, m_direct = false, m_renameDue = false, m_renameEachStore = false;
  UINT m_currentBegin = 0, m_currentEnd = 0;
  struct { uint32_t count = 0; uint32_t increment() { return ++count; }
           uint32_t decrement() { return count ? --count : 0; } } m_lockCount;
  void refreshWholeMirror();
  bool renameBeforeStore();
  void refreshRange(UINT begin, UINT end);
  void lockWrite(DWORD Flags);
  void unlock();
  explicit MTLD3D9VertexBuffer(std::vector<uint8_t> &mirror) {
    m_hostPtr = mirror.data();
    m_size = static_cast<UINT>(mirror.size());
    auto first = std::make_unique<Name>();
    first->bytes.assign(mirror.size(), 0xab);
    m_dynamic.d.gens.push_back(std::move(first));
  }
};
'''

FIXTURE_TAIL = r'''
struct Recorded { size_t gen; UINT begin, end; std::vector<uint8_t> want; };
struct Model {
  std::vector<uint8_t> mirror;
  MTLD3D9VertexBuffer vb;
  std::vector<Recorded> draws;
  explicit Model(UINT size) : mirror(size), vb(mirror) {}
  void record(UINT begin, UINT end) {
    draws.push_back({vb.m_dynamic.d.gens.size() - 1, begin, end,
                     std::vector<uint8_t>(mirror.begin() + begin, mirror.begin() + end)});
  }
  void draw(UINT begin, UINT end) {   // DrawPrimitive: the plan's range
    vb.refreshRange(begin, end);
    end = std::min<UINT>(end, (UINT)mirror.size());
    if (begin < end) record(begin, end);
  }
  void drawWhole() {                   // any other draw: the whole buffer, read anywhere
    vb.refreshWholeMirror();
    record(0, (UINT)mirror.size());
  }
  void verify() {
    for (auto &d : draws) {
      auto &bytes = vb.m_dynamic.d.gens[d.gen]->bytes;
      assert(std::equal(d.want.begin(), d.want.end(), bytes.begin() + d.begin));
    }
  }
};
static void reset_counters() {
  g_stored = g_store_calls = 0;
  g_rename_calls = g_rename_failures = g_drains = g_in_place = g_warns = 0;
  g_drain_ok = true; g_gpu_idle = false;
}
static bool overlaps(UINT b, UINT e, const std::vector<std::pair<UINT, UINT>> &ranges) {
  for (auto &r : ranges) if (b < r.second && r.first < e) return true;
  return false;
}
static void random_run(uint32_t seed, UINT size, bool mixed) {
  std::mt19937 rng(seed);
  Model m(size);
  for (auto &b : m.mirror) b = (uint8_t)rng();
  m.vb.lockWrite(0);
  m.vb.unlock();
  std::vector<std::pair<UINT, UINT>> in_use;
  bool locked = false, writable = false, nooverwrite = false;
  for (int step = 0; step < 600; ++step) {
    unsigned op = rng() % 10;
    if (!locked && op < 3) {
      static const DWORD choices[] = {0, D3DLOCK_DISCARD, D3DLOCK_NOOVERWRITE, D3DLOCK_NOOVERWRITE,
                                      D3DLOCK_NOOVERWRITE, D3DLOCK_READONLY};
      DWORD flags = choices[rng() % 6];
      m.vb.lockWrite(flags);
      locked = true;
      writable = !(flags & D3DLOCK_READONLY);
      nooverwrite = flags & D3DLOCK_NOOVERWRITE;
      if (writable && !nooverwrite) in_use.clear();
    } else if (locked && writable && op < 6) {
      for (int tries = 0; tries < 8; ++tries) {
        UINT b = rng() % size, e = std::min<UINT>(size, b + 1 + rng() % 96);
        if (nooverwrite && overlaps(b, e, in_use)) continue;
        for (UINT i = b; i < e; ++i) m.mirror[i] = (uint8_t)rng();
        break;
      }
    } else if (locked && op < 7) {
      m.vb.unlock();
      locked = false;
    } else if (mixed && op == 7) {
      m.drawWhole();
      in_use.push_back({0, size});
    } else {
      UINT b = rng() % size, e = b + 1 + rng() % 128;
      m.draw(b, e);
      in_use.push_back({b, std::min<UINT>(e, size)});
    }
  }
  m.verify();
}
static d9vb::Stream S(uintptr_t id, uint32_t size, uint32_t offset, uint32_t stride, uint32_t freq = 1) {
  d9vb::Stream s; s.id = id; s.size = size; s.offset = offset; s.stride = stride; s.freq = freq; return s;
}
static d9vb::Element E(uint8_t stream, uint16_t offset, uint8_t type, uint8_t method = 0) {
  d9vb::Element e; e.stream = stream; e.offset = offset; e.type = type; e.method = method; return e;
}
static void plans() {
  d9vb::Stream st[16]; d9vb::Plan p[16];
  // Resident Evil 4: one stream, stride 32 (float3 position, D3DCOLOR, float2 uv), 3 vertices from vertex 10.
  st[0] = S(1, 4u << 20, 0, 24);
  d9vb::Element re4[] = {E(0, 0, 2), E(0, 12, 4), E(0, 16, 1), E(0xff, 0, 17)};
  assert(d9vb::planDraw(st, re4, 4, 10, 3, p) == 1 && p[0].ranged && p[0].begin == 240 && p[0].end == 312);
  // The stream offset counts; the end is clipped to the buffer; a range outside it keeps the whole copy.
  st[0] = S(1, 1000, 100, 24);
  assert(d9vb::planDraw(st, re4, 4, 30, 10, p) == 1 && p[0].begin == 820 && p[0].end == 1000);
  assert(d9vb::planDraw(st, re4, 4, 40, 3, p) == 0 && !p[0].ranged);
  // No overflow: a huge start lands outside the buffer.
  st[0] = S(1, 1000, 0, 64);
  assert(d9vb::planDraw(st, re4, 4, 0xfffffff0u, 4, p) == 0);
  // Two streams: each its own range; the same buffer on both: neither.
  st[0] = S(1, 4096, 0, 12); st[1] = S(2, 4096, 64, 8);
  d9vb::Element two[] = {E(0, 0, 2), E(1, 0, 1), E(0xff, 0, 17)};
  assert(d9vb::planDraw(st, two, 3, 2, 4, p) == 2 && p[0].begin == 24 && p[0].end == 72 && p[1].begin == 80 && p[1].end == 112);
  st[1].id = 1;
  assert(d9vb::planDraw(st, two, 3, 2, 4, p) == 0 && !p[0].ranged && !p[1].ranged);
  st[1].id = 2;
  // Instancing data on a stream, a stride of 0, an element past the stride, an unknown type or a method other than DEFAULT:
  // that stream keeps the whole copy, the other is still ranged.
  st[1].freq = 0x80000001u; assert(d9vb::planDraw(st, two, 3, 2, 4, p) == 1 && p[0].ranged && !p[1].ranged); st[1].freq = 1;
  st[1].stride = 0; assert(d9vb::planDraw(st, two, 3, 2, 4, p) == 1 && !p[1].ranged); st[1].stride = 8;
  d9vb::Element past[] = {E(0, 0, 2), E(1, 4, 1), E(0xff, 0, 17)};
  assert(d9vb::planDraw(st, past, 3, 2, 4, p) == 1 && p[0].ranged && !p[1].ranged);
  d9vb::Element unknown[] = {E(0, 0, 2), E(1, 0, 40), E(0xff, 0, 17)};
  assert(d9vb::planDraw(st, unknown, 3, 2, 4, p) == 1 && !p[1].ranged);
  d9vb::Element method[] = {E(0, 0, 2), E(1, 0, 1, 6), E(0xff, 0, 17)};
  assert(d9vb::planDraw(st, method, 3, 2, 4, p) == 1 && !p[1].ranged);
  // A bound stream no element reads keeps the whole copy; a bad stream number in the declaration: every stream whole.
  d9vb::Element only0[] = {E(0, 0, 2), E(0xff, 0, 17)};
  assert(d9vb::planDraw(st, only0, 2, 2, 4, p) == 1 && p[0].ranged && !p[1].ranged);
  d9vb::Element bad[] = {E(0, 0, 2), E(0xfe, 0, 1), E(0xff, 0, 17)};
  assert(d9vb::planDraw(st, bad, 3, 2, 4, p) == 0 && !p[0].ranged);
  // No vertices: nothing ranged.
  assert(d9vb::planDraw(st, two, 3, 0, 0, p) == 0);
  // Every D3DDECLTYPE has its size.
  static const uint32_t sizes[] = {4, 8, 12, 16, 4, 4, 4, 8, 4, 4, 8, 4, 8, 4, 4, 4, 8};
  for (uint8_t t = 0; t < 17; ++t) assert(d9vb::declTypeSize(t) == sizes[t]);
  assert(d9vb::declTypeSize(17) == 0);
}
int main() {
  plans();
  assert(d9vb::rangeRefreshEnabled());
  reset_counters();
  for (uint32_t seed = 1; seed <= 300; ++seed) random_run(seed, 64 + seed % 7 * 512 + seed % 5, false);
  for (uint32_t seed = 301; seed <= 600; ++seed) random_run(seed, 64 + seed % 7 * 512 + seed % 5, true);

  // Resident Evil 4: a NOOVERWRITE lock of a few bytes before each of 210 draws of a 3.8 MB buffer stores only those bytes
  // and renames nothing, where the whole copy stored 3.8 MB per draw.
  { reset_counters(); const UINT size = 3800 * 1024; Model m(size);
    UINT at = 0;
    for (int i = 0; i < 210; ++i) {
      const UINT n = 24 * (1 + i % 10);
      m.vb.lockWrite(D3DLOCK_NOOVERWRITE);
      for (UINT k = 0; k < n; ++k) m.mirror[at + k] = (uint8_t)(i + k);
      m.vb.unlock();
      m.draw(at, at + n);
      at += n;
    }
    assert(g_stored == at && g_rename_calls == 0);
    m.verify(); }

  // A whole refresh after range stores: everything current, nothing more stored for a range inside it.
  { reset_counters(); Model m(8192);
    m.vb.lockWrite(0); m.vb.unlock();
    m.draw(0, 100); m.drawWhole();
    const uint64_t after = g_stored;
    m.draw(200, 300); assert(g_stored == after && !m.vb.m_dirty);
    m.verify(); }
  // While a plain lock is held, a whole refresh then a range: the range renames again and keeps its own copy.
  { reset_counters(); Model m(4096);
    m.vb.lockWrite(D3DLOCK_DISCARD);
    std::memset(m.mirror.data(), 1, 4096); m.drawWhole();
    std::memset(m.mirror.data(), 2, 256); m.draw(0, 256);
    m.vb.unlock();
    m.verify(); }
  std::puts("ok");
}
'''

OFF_MAIN = r'''
int main() {
  g_env = "";
  assert(!d9vb::rangeRefreshEnabled());
  std::puts("ok");
}
'''


def extract(source, head):
    start = source.index(head)
    return source[start:source.index('\n}\n', start) + 3]


def lock_block(source):
    start = source.index('MTLD3D9VertexBuffer::Lock(UINT OffsetToLock')
    begin = source.index('  if (buffer_lock_updates_dirty(Flags)) {', start)
    end = source.index('\n  }\n', source.index('m_renameEachStore = true;', begin)) + 5
    return source[begin:end]


def unlock_block(source):
    start = source.index('MTLD3D9VertexBuffer::Unlock() {')
    begin = source.index('  if (m_lockCount.decrement() == 0) {', start)
    return source[begin:source.index('\n  }\n', begin) + 5]


def compile_and_run(folder, name, text, include):
    src = folder / (name + '.cpp')
    src.write_text(text)
    cxx = shutil.which('c++') or shutil.which('clang++') or shutil.which('g++')
    flags = ['-std=c++20', '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-I', str(include)]
    if sys.platform != 'win32':
        flags += ['-fsanitize=address,undefined', '-fno-sanitize-recover=all']
    build = subprocess.run([cxx, *flags, str(src), '-o', str(folder / name)], capture_output=True, text=True)
    if build.returncode != 0:
        print(build.stdout + build.stderr)
        return False
    run = subprocess.run([str(folder / name)], capture_output=True, text=True)
    if run.returncode != 0:
        print(run.stdout + run.stderr)
    return run.returncode == 0 and run.stdout.strip() == 'ok'


dxmt = root / 'dxmt'
if not (dxmt / 'src/d3d9/d3d9_buffer.cpp').exists() or not shutil.which('git') or not (
        shutil.which('c++') or shutil.which('clang++') or shutil.which('g++')):
    print('SKIP: dxmt not checked out, or no git / C++ compiler: patch not applied or run')
else:
    with tempfile.TemporaryDirectory() as tmp:
        # A copy of dxmt/src, so the check neither needs dxmt to be a git checkout nor touches it.
        work = Path(tmp) / 'dxmt'
        shutil.copytree(dxmt / 'src', work / 'src', symlinks=True)
        subprocess.run(['git', 'init', '-q'], cwd=work, check=True)
        ok = True
        # apply.sh's order: patches stack on the same lines, so take out from the top down every one the copy already has,
        # then apply them all in order.
        ordered = sorted(patches.glob('*.patch'))
        for p in reversed(ordered):
            if subprocess.run(['git', 'apply', '--reverse', '--check', str(p)], cwd=work, capture_output=True).returncode == 0:
                subprocess.run(['git', 'apply', '--reverse', str(p)], cwd=work, check=True)
        for p in ordered:
            r = subprocess.run(['git', 'apply', str(p)], cwd=work, capture_output=True, text=True)
            if r.returncode != 0:
                print(p.name, r.stderr)
                ok = False
                break
        check(ok, 'every dxmt patch applies in order, as apply.sh applies them')
        if ok:
            d9 = work / 'src/d3d9'
            source = (d9 / 'd3d9_buffer.cpp').read_text(encoding='utf-8')
            stats_start = source.index('// MTLD3D9VertexBuffer::refreshRange (DXMT_D9_VB_RANGE')
            stats = source[stats_start:source.index('\n}\n', stats_start) + 3]
            body = ('struct IndexRangeStats { uint64_t stores = 0, stored = 0, whole = 0, renames = 0; };\n' + stats + '\n' +
                    extract(source, 'bool\nd9vb::rangeRefreshEnabled() {') + '\n' +
                    extract(source, 'void\nMTLD3D9VertexBuffer::refreshWholeMirror() {') + '\n' +
                    extract(source, 'bool\nMTLD3D9VertexBuffer::renameBeforeStore() {') + '\n' +
                    extract(source, 'void\nMTLD3D9VertexBuffer::refreshRange(UINT begin, UINT end) {') + '\n' +
                    'void\nMTLD3D9VertexBuffer::lockWrite(DWORD Flags) {\n' + lock_block(source) +
                    '  m_lockCount.increment();\n}\n' +
                    'void\nMTLD3D9VertexBuffer::unlock() {\n' + unlock_block(source) + '}\n')
            head = FIXTURE_HEAD + '#include "d3d9_vb_range.hpp"\n'
            folder = Path(tmp)
            check(compile_and_run(folder, 'vb_range', head + body + FIXTURE_TAIL, d9),
                  'the plan and the patched vertex buffer: ranges, every whole-copy case, random mixed sequences, RE4 pattern')
            check(compile_and_run(folder, 'vb_range_off', head + body + OFF_MAIN, d9), 'off without DXMT_D9_VB_RANGE=1')
            # The vertex buffer's refreshRange is the index buffer's, line for line, but for its counters.
            ib = extract(source, 'void\nMTLD3D9IndexBuffer::refreshRange(UINT begin, UINT end) {')
            vb = extract(source, 'void\nMTLD3D9VertexBuffer::refreshRange(UINT begin, UINT end) {')

            def code(t):
                lines = [l.split('//')[0].rstrip() for l in t.split('\n')[2:]]
                return [l for l in lines if l.strip() and 'RangeStats' not in l and 'RangeStore' not in l
                        and 'indexRangeEnabled' not in l and l.strip() not in ('refreshWholeMirror();', 'return;', '}')]
            check(code(ib) == code(vb) and len(code(vb)) > 30, 'refreshRange is the index buffer\'s, unchanged')

sys.exit(1 if failures else 0)
