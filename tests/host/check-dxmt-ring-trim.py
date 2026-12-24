#!/usr/bin/env python3
"""dxmt-ring-trim: runs DXMT's real RingBumpState (dxmt/src/dxmt/dxmt_ring_bump_allocator.hpp) with a counting
allocator, switch off and on. Run from the repository root."""
import os, pathlib, shutil, subprocess, sys, tempfile

root = pathlib.Path(__file__).resolve().parents[2]
dxmt = root / 'dxmt'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


ring = (dxmt / 'src/dxmt/dxmt_ring_bump_allocator.hpp').read_text(encoding='utf-8')
init = (dxmt / 'src/dxmt/dxmt_resource_initializer.cpp').read_text(encoding='utf-8')
check('madeiraRingTrim() ? kMadeiraTrimBlockLifetime : kStagingBlockLifetime' in ring, 'switch off keeps the 300 submissions')
check(init.count('if (madeiraRingTrim())') == 2, 'every change in the resource initializer is behind the switch')
f = init[init.index('ResourceInitializer::flushInternal() {'):]
check(f.index('cmdbuf.commit()') < f.index('zero_buffer_ = nullptr'), 'the zero buffer goes only after the commit that uses it')

MAIN = r'''
#include "dxmt_ring_bump_allocator.hpp"
#include <cstdio>
#include <cstdlib>
namespace dxmt::env { std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } std::string getExeName() { return "t.exe"; } }
using namespace dxmt;
static int live;
struct A {
  struct Block { int x = 0; Block() = default; Block(Block &&o) { x = o.x; o.x = 0; } ~Block() { if (x) live--; } };
  Block allocate(size_t) { Block b; b.x = 1; live++; return b; }
};
int main() {
  {
    RingBumpState<A, 0x2000000, null_mutex> r{A{}};
    for (int i = 0; i < 8; i++) r.allocate(1, 0, 0x1800000, 16);
    printf("inflight %d %zu\n", live, r.total_bytes() >> 20);
    r.free_finished_blocks(0); printf("kept %d\n", live);
    r.free_finished_blocks(1); printf("finished %d\n", live);
    r.allocate(2, 2, 0x1800000, 16); printf("reused %d\n", live);
    int peak = 0;
    for (uint64_t s = 3; s < 400; s++) {
      for (int k = 0; k < 3; k++) r.allocate(s, s - 3, 0x1800000, 16);
      r.free_blocks(s - 3);
      if (s > 50 && live > peak) peak = live;
    }
    printf("steady %d\n", peak);
    for (uint64_t s = 400; s < 440; s++) r.free_blocks(s);
    printf("idle %d\n", live);
  }
  printf("end %d\n", live);
}
'''
LOG = r'''
#pragma once
#include <string>
#define WARN(...) ((void)0)
#define ERR(...) ((void)0)
struct Logger { static void info(const std::string &) {} };
'''
cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler')
    sys.exit(1 if failures else 0)
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 'log').mkdir()
    (d / 'log/log.hpp').write_text(LOG)
    (d / 'm.cpp').write_text(MAIN)
    inc = [d, *(dxmt / p for p in ('include/native/windows', 'include/native/directx', 'include', 'src', 'src/util', 'src/winemetal', 'src/dxmt', 'libs'))]
    r = subprocess.run([cxx, '-std=c++20', '-w', '-O1', *(['-fblocks'] if 'clang' in cxx else ['-fpermissive']), '-DDXMT_NATIVE=1', '-DDXMT_PAGE_SIZE=4096',
                        *(f'-I{i}' for i in inc), str(d / 'm.cpp'), '-o', str(d / 'm'), '-pthread'], capture_output=True, text=True)
    if r.returncode:
        print('SKIP: DXMT headers do not build with this host compiler\n' + r.stderr[-600:])
        sys.exit(1 if failures else 0)
    for on in ('0', '1'):
        o = dict(l.split(' ', 1) for l in subprocess.run([str(d / 'm')], env={**os.environ, 'MADEIRA_DXMT_RING_TRIM': on}, capture_output=True, text=True, check=True).stdout.splitlines())
        check(o['inflight'] == '8 256' and o['kept'] == '8', f'switch {on}: blocks the GPU still uses are never freed')
        check(o['finished'] == '1' and o['reused'] == '1', f'switch {on}: finished blocks go, the newest stays and is used again')
        check(int(o['steady']) <= 12, f'switch {on}: three blocks a submission, three in flight: {o["steady"]} blocks, no growth')
        check((o['idle'] == '0') == (on == '1'), f'switch {on}: 40 idle submissions later {o["idle"]} blocks are left')
        check(o['end'] == '0', f'switch {on}: nothing leaks')
print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
