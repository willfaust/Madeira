#!/usr/bin/env python3
"""d9-indexed-vertex-range: which vertices an indexed Direct3D 9 draw reads (d9vb::indexedVertices), compiled and run."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
d9 = root / 'dxmt/src/d3d9'
dev = (d9 / 'd3d9_device.cpp').read_text()
assert dev.count('d9vb::indexedVertices(') == 1 and 'vb_first, vb_count);' in dev
assert '== "1"' in (d9 / 'd3d9_buffer.cpp').read_text().split('DXMT_D9_VB_RANGE_INDEXED")')[1][:8]
cxx = shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler')
    sys.exit(0)
TEST = r'''
#include "d3d9_vb_range.hpp"
#include <cassert>
#include <cstdlib>
#include <vector>
using namespace dxmt::d9vb;
int main() {
  uint32_t f = 0, n = 0;
  uint16_t a[] = {5, 9, 7};
  assert(indexedVertices(a, 6, 2, 0, f, n) && f == 5 && n == 5);
  assert(indexedVertices(a, 6, 2, -5, f, n) && f == 0 && n == 5);
  assert(!indexedVertices(a, 6, 2, -6, f, n));                    // a vertex before 0
  assert(indexedVertices(a, 6, 2, 100000, f, n) && f == 100005 && n == 5);
  assert(!indexedVertices(a, 0, 2, 0, f, n) && !indexedVertices(nullptr, 6, 2, 0, f, n));
  assert(!indexedVertices(a, 5, 2, 0, f, n) && !indexedVertices(a, 6, 3, 0, f, n));
  uint16_t r[] = {1, 0xffff, 2};
  assert(!indexedVertices(r, 6, 2, 0, f, n));                     // strip restart
  uint32_t b[] = {70000, 70002, 0x7ffffffe};
  assert(indexedVertices(b, 8, 4, 0, f, n) && f == 70000 && n == 3);
  assert(!indexedVertices(b, 12, 4, 1, f, n));                    // past the largest vertex number
  std::vector<uint16_t> big(kMaxIndexBytes / 2 + 1);
  assert(indexedVertices(big.data(), kMaxIndexBytes, 2, 0, f, n) && !indexedVertices(big.data(), kMaxIndexBytes + 2, 2, 0, f, n));
  srand(1);                                                       // every index read is inside the range, and both ends are used
  for (int t = 0; t < 2000; ++t) {
    uint16_t v[33]; int k = 1 + rand() % 33, base = rand() % 50; bool lo = false, hi = false;
    for (int i = 0; i < k; ++i) v[i] = uint16_t(rand() % 65000);
    assert(indexedVertices(reinterpret_cast<char *>(v), k * 2, 2, base, f, n));
    for (int i = 0; i < k; ++i) { uint32_t x = v[i] + base; assert(x >= f && x < f + n); lo |= x == f; hi |= x == f + n - 1; }
    assert(lo && hi);
  }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    (Path(tmp) / 't.cpp').write_text(TEST)
    subprocess.run([cxx, '-std=c++20', '-I', str(d9), f'{tmp}/t.cpp', '-o', f'{tmp}/t'], check=True)
    subprocess.run([f'{tmp}/t'], check=True)
print('OK: the vertex range of an indexed draw covers every vertex its indices name, and nothing is guessed')
