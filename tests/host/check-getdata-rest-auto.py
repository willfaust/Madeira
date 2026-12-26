#!/usr/bin/env python3
"""getdata-rest-auto (build/dxmt-patches/0100): the rest between Direct3D 11 query polls arms itself on a measured storm.

Compiles dxmt_getdata_storm.hpp as it is and d3d11GetDataParkMode() out of d3d11_context_imm.cpp against small fakes, then runs
them on poll counts from player logs. Also checks that AccountGpuTime arms it and that the shipped DXMT patch holds the same code."""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
imm = (root / 'dxmt/src/d3d11/d3d11_context_imm.cpp').read_text(encoding='utf-8')
queue = (root / 'dxmt/src/dxmt/dxmt_command_queue.cpp').read_text(encoding='utf-8')
patch = (root / 'build/dxmt-patches/0100-getdata-rest-auto.patch').read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += not condition


added = [l[1:] for l in patch.splitlines() if l.startswith('+') and not l.startswith('+++')]
sources = '\n'.join(p.read_text(encoding='utf-8') for p in (root / 'dxmt/src').rglob('*') if p.name in (
    'd3d11_context_imm.cpp', 'dxmt_command_queue.cpp', 'dxmt_command_queue.hpp', 'dxmt_getdata_storm.hpp'))
check(all(l in sources for l in added), 'dxmt/src holds every line of patch 0100')
arm = queue.index('getdataPollStorm(pe + po, frames)')
check(queue.index('take(g_perf.polls_other)') < arm < queue.index('perf_.window_frame = frame;', arm),
      'AccountGpuTime arms it from the counts of the window it has just closed')

start = imm.index('static int\nd3d11GetDataParkMode()')
mode = imm[start:imm.index('\n}\n', start) + 3]
fixture = r'''
#include "dxmt_getdata_storm.hpp"
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <string>
using namespace dxmt;
std::atomic<bool> g_getdata_storm{false};
namespace env { std::string getEnvVar(const char *n) { const char *v = getenv(n); return v ? v : ""; } }
struct Logger { static void info(const std::string &) {} };
''' + mode + r'''
int main() {
  int before = d3d11GetDataParkMode();
  g_getdata_storm = true;
  printf("%d%d", before, d3d11GetDataParkMode());
  /* polls per frame out of player logs: Stray, Silksong, The Killing Antidote, ASTRONEER | A.A.U. Black Site's highest, Kena, a quiet game */
  for (double p : {331000., 346000., 60000., 32000., 10689., 6583., 39.})
    printf("%d", getdataPollStorm(p * 64, 64));
  printf("%d\n", getdataPollStorm(5, 0));
}
'''
cxx = shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler')
else:
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / 't.cpp').write_text(fixture)
        exe = str(Path(tmp) / 't')
        subprocess.run([cxx, '-std=c++20', '-Wall', '-Werror', '-I', str(root / 'dxmt/src/dxmt'), tmp + '/t.cpp', '-o', exe], check=True)
        for value, want in ((None, '02'), ('', '02'), ('0', '00'), ('1', '11'), ('2', '22'), ('off', '00')):
            env = {} if value is None else {'MADEIRA_D3D11_GETDATA_PARK': value}
            out = subprocess.run([exe], env=env, capture_output=True, text=True, check=True).stdout.strip()
            check(out == want + '1111000' + '0', f'setting {value!r}: mode before and after a storm {out[:2]}, storms {out[2:]}')
sys.exit(1 if failures else 0)
