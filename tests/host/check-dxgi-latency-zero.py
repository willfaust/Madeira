#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DXGI_LATENCY_ZERO: SetMaximumFrameLatency(0) means the default of 3, not "wait for this frame".

Runs the real SetMaximumFrameLatency (d3d11_device.cpp) with the real SetMaxLatency and the real wait of PresentBoundary
(dxmt_command_queue.hpp), cut out of the source.
"""
import os, pathlib, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
src = dxmt_patched.root() / 'dxmt/src'


def cut(text, start):
    begin = text.index(start)
    i = text.index('{', begin)
    depth = 0
    while True:
        depth += (text[i] == '{') - (text[i] == '}')
        i += 1
        if not depth:
            return text[begin:i]


device = (src / 'd3d11/d3d11_device.cpp').read_text(encoding='utf-8')
queue = (src / 'dxmt/dxmt_command_queue.hpp').read_text(encoding='utf-8')
code = '''
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#define override
#define STDMETHODCALLTYPE
#define likely(x) (x)
#define S_OK 0
typedef int HRESULT; typedef unsigned UINT;
using clock_ = std::chrono::steady_clock;
#define clock clock_
namespace env { std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } }
struct Fence { uint64_t last = 0; void wait(uint64_t v) { last = v; } };
struct FrameStatistics { std::chrono::nanoseconds present_latency_interval{}; uint32_t latency = 0; void reset() {} };
struct Stats { FrameStatistics s; void compute(uint64_t) {} FrameStatistics &at(uint64_t) { return s; } };
struct Queue {
  Stats statistics; uint64_t frame_count = 0; uint32_t max_latency_ = 3; uint32_t forced_latency_ = 0; Fence frame_latency_fence_;
''' + cut(queue, '  void\n  PresentBoundary() {') + '\n' + cut(queue, '  void SetMaxLatency(uint32_t value) {') + ''';
};
struct Device { Queue cmd_queue_;
''' + cut(device, '  HRESULT STDMETHODCALLTYPE SetMaximumFrameLatency(UINT MaxLatency) override {') + '''
};
int main(int, char **argv) {
  Device d;
  if (argv[1][0] != '-') d.SetMaximumFrameLatency(atoi(argv[1]));
  for (int i = 0; i < 10; i++) d.cmd_queue_.PresentBoundary();
  printf("%d", (int)(d.cmd_queue_.frame_count - d.cmd_queue_.frame_latency_fence_.last));
}
'''
cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler')
    sys.exit(0)
bad = 0
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 'm.cpp').write_text(code)
    subprocess.run([cxx, '-std=c++20', '-w', '-o', str(d / 'm'), str(d / 'm.cpp')], check=True)
    for ask, switch, want, logged in (('0', None, '3', True), ('0', '0', '0', False), ('-', None, '3', False),
                                      ('1', None, '1', False), ('2', None, '2', False), ('16', None, '16', False)):
        e = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXGI_LATENCY_ZERO'}
        if switch is not None:
            e['MADEIRA_DXGI_LATENCY_ZERO'] = switch
        r = subprocess.run([str(d / 'm'), ask], env=e, capture_output=True, text=True, timeout=20)
        # a latency of 16 is never reached in 10 frames: nothing was waited for
        want = '10' if ask == '16' else want
        ok = (r.stdout, '[dxgi-latency-zero]' in r.stderr) == (want, logged)
        bad += not ok
        print(('PASS' if ok else 'FAIL') + f': asked {ask}, switch {switch}: waits {r.stdout} frames back, line {logged}')
print('ALL PASS' if not bad else f'{bad} FAILED')
sys.exit(1 if bad else 0)
