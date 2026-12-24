#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(fex-tracker-own-heap) The lists FEX's code tracker grows while it holds its lock take no memory from the program's own
heap (Path of Exile 2 froze: one thread held the heap and waited for the tracker, another held the tracker and waited for
the heap). The production allocator from FEX patch 0112 runs here with a counting `operator new` as the program's heap."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
failures = 0
def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += 0 if ok else 1
patch = (root / 'build/fex-patches/0112-fex-tracker-own-heap.patch').read_text()
added = '\n'.join(l[1:] for l in patch.splitlines() if l.startswith('+') and not l.startswith('+++'))
for name in ('TrackerVector<SectionView> SectionViews;', 'using Intervals = TrackerVector<', 'TrackerVector<HANDLE> Stale;',
             'TrackerVector<std::pair<uint64_t, uint64_t>> Recheck;', 'TrackerAlloc<std::pair<const DWORD, FreeingRange>>> FreeingRanges;'):
    check(name in added, 'own memory: ' + name)
check('EnvSwitchOn(Cached, "MADEIRA_FEX_TRACKER_OWN_HEAP")' in added, 'off switch, on by default')
block = added[added.index('bool TrackerOwnHeap();'):added.index('using TrackerVector = std::vector<T, TrackerAlloc<T>>;')] + 'using TrackerVector = std::vector<T, TrackerAlloc<T>>;\n'
main = r'''
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <memory>
#include <new>
#include <unordered_map>
#include <vector>
static int Program, Fex;
void* operator new(std::size_t N) { ++Program; return std::malloc(N); }
void operator delete(void* P) noexcept { if (P) { --Program; } std::free(P); }
void operator delete(void* P, std::size_t) noexcept { if (P) { --Program; } std::free(P); }
namespace fextl { template<class T> struct FEXAlloc {
  T* allocate(std::size_t N) { ++Fex; return static_cast<T*>(std::malloc(N * sizeof(T))); }
  void deallocate(T* P, std::size_t) { --Fex; std::free(P); } }; }
BLOCK
static bool On;
bool TrackerOwnHeap() { return On; }
int main(int argc, char**) {
  On = argc == 1;
  int MaxProgram = 0, MaxFex = 0;
  {
    TrackerVector<long> V;
    std::unordered_map<unsigned, TrackerVector<long>, std::hash<unsigned>, std::equal_to<unsigned>, TrackerAlloc<std::pair<const unsigned, TrackerVector<long>>>> M;
    for (int i = 0; i < 1000; ++i) { V.push_back(i); M.insert_or_assign(i % 7, V); }
    TrackerVector<long> W = std::move(V); W.erase(W.begin());
    MaxProgram = Program; MaxFex = Fex;
  }
  std::printf("%d %d %d %d\n", MaxProgram > 0, MaxFex > 0, Program, Fex);
}
'''.replace('BLOCK', block)
cxx = os.environ.get('CXX') or shutil.which('c++') or 'clang++'
with tempfile.TemporaryDirectory() as tmp:
    (Path(tmp) / 'm.cpp').write_text(main)
    built = subprocess.run([cxx, '-std=c++20', '-o', tmp + '/m', tmp + '/m.cpp'], capture_output=True, text=True)
    check(built.returncode == 0, 'the production allocator compiles' + ('' if built.returncode == 0 else ': ' + built.stderr[-1500:]))
    if built.returncode == 0:
        on = subprocess.run([tmp + '/m'], capture_output=True, text=True).stdout.strip()
        off = subprocess.run([tmp + '/m', 'off'], capture_output=True, text=True).stdout.strip()
        check(on == '0 1 0 0', 'on: nothing from the program\'s heap, everything given back (' + on + ')')
        check(off == '1 0 0 0', 'off: the program\'s heap as before, everything given back (' + off + ')')
sys.exit(1 if failures else 0)
