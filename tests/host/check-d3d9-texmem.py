#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Direct3D 9 GetAvailableTextureMem reports the whole video budget (ml-er7).

dxgi_adapter.cpp has reported recommendedMaxWorkingSetSize whole since ml1042,
but available_texture_mem_bytes (dxmt/src/d3d9/d3d9_texture_mem.hpp) still
halved it on unified memory. Compiles the helper on the host and checks:
- the whole budget on unified memory, no halving;
- halve_unified = true (MADEIRA_D9_TEXMEM_FULL=0) gives the old numbers exactly;
- the 64 MB floor while the app is under the ceiling, never above the ceiling
  or raw_budget - used, and 0 at or past the ceiling;
- the 4 GB report cap, the DXMT_MAX_VRAM_MB ceiling and the megabyte mask;
- the device reads MADEIRA_D9_TEXMEM_FULL once: "0" old, "1"/unset/other new.
"""
from pathlib import Path
import subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
header = root / 'dxmt/src/d3d9/d3d9_texture_mem.hpp'
device = (root / 'dxmt/src/d3d9/d3d9_device.cpp').read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


check('const std::string v = env::getEnvVar("MADEIRA_D9_TEXMEM_FULL");' in device
      and 'if (v == "0")\n      return true;' in device and 'if (v == "1")\n      return false;' in device
      and 'return false; // default: full' in device and 'MADEIRA_D9_TEXMEM_HALF' not in device,
      'the device reads MADEIRA_D9_TEXMEM_FULL once: "0" = old halving, "1"/unset/other = full')
check(device.count('available_texture_mem_bytes(') == 1 and 'cap_bytes, used,\n      halve_unified' in device,
      'the device passes the switch to the helper')

DRIVER = r'''
#include "d3d9_texture_mem.hpp"
#include <cstdio>
using namespace dxmt;
static int fails = 0;
static void eq(uint32_t got, uint64_t want, const char *what) {
  if (got != (uint32_t)want) { std::printf("FAIL: %s: got %u MB (%u) want %llu MB\n", what, got >> 20, got,
                                           (unsigned long long)(want >> 20)); fails++; }
  else std::printf("PASS: %s\n", what);
}
static uint32_t ref_old(uint64_t raw, bool unified, uint64_t cap, int64_t used) {
  uint64_t b = raw; if (unified) b /= 2;
  if (b > 0xfff00000ull) b = 0xfff00000ull;
  if (cap && b > cap) b = cap;
  if (used > 0) { uint64_t u = (uint64_t)used; b = u >= b ? 0 : b - u; }
  return (uint32_t)b & 0xfff00000u;
}
int main() {
  const uint64_t MB = 1ull << 20;
  eq(available_texture_mem_bytes(1536 * MB, true, 0, 0, false), 1536 * MB, "unified: whole budget");
  eq(available_texture_mem_bytes(1536 * MB, true, 1024 * MB, 0, false), 1024 * MB, "i386 ceiling still applies");
  eq(available_texture_mem_bytes(768 * MB, true, 1024 * MB, 100 * MB, false), 668 * MB, "subtracts used");
  eq(available_texture_mem_bytes(8192 * MB, true, 0, 0, false), 0xfff00000ull, "4 GB report cap");
  eq(available_texture_mem_bytes(1536 * MB, true, 1024 * MB, 1000 * MB, false), 64 * MB, "floor below ceiling");
  eq(available_texture_mem_bytes(1536 * MB, true, 1024 * MB, 1024 * MB, false), 0, "0 at the ceiling");
  eq(available_texture_mem_bytes(1536 * MB, true, 1024 * MB, 2000 * MB, false), 0, "0 past the ceiling");
  eq(available_texture_mem_bytes(1000 * MB, true, 32 * MB, 1 * MB, false), 32 * MB, "floor never above the ceiling");
  eq(available_texture_mem_bytes(1000 * MB, true, 0, 990 * MB, false), 10 * MB,
     "floor never above raw_budget - used");
  eq(available_texture_mem_bytes(0, true, 0, 0, false), 0, "no budget reads 0");
  eq(available_texture_mem_bytes(0, true, 0, 5 * MB, false), 0, "no budget with use reads 0");
  // Old behaviour, bit for bit, on a grid.
  int64_t useds[] = {-5, 0, 1, (int64_t)MB - 1, 63 * (int64_t)MB, 383 * (int64_t)MB, 767 * (int64_t)MB,
                     1023 * (int64_t)MB, 5000 * (int64_t)MB};
  uint64_t raws[] = {0, 256 * MB, 768 * MB, 1024 * MB, 1536 * MB + 12345, 6144 * MB, 12000 * MB};
  uint64_t caps[] = {0, 64 * MB, 1024 * MB};
  int bad = 0, n = 0;
  for (uint64_t r : raws) for (uint64_t c : caps) for (int64_t u : useds) for (int un = 0; un < 2; un++) {
    n++;
    if (available_texture_mem_bytes(r, un, c, u, true) != ref_old(r, un, c, u)) bad++;
    uint32_t v = available_texture_mem_bytes(r, un, c, u, false);
    if (v & 0xFFFFF) bad++;
    uint64_t ceil = r > 0xfff00000ull ? 0xfff00000ull : r; if (c && ceil > c) ceil = c;
    if (v > ceil) bad++;
    if (u > 0 && (uint64_t)u >= ceil && v != 0) bad++;
    if (v < ref_old(r, false, c, u)) bad++;  // new never reports less than old non-halved
  }
  if (bad) { std::printf("FAIL: grid (%d of %d)\n", bad, n); fails++; }
  else std::printf("PASS: grid: halve_unified=true matches the old helper; new is masked, <= ceiling, 0 past it (%d cases)\n", n);
  return fails ? 1 : 0;
}
'''

with tempfile.TemporaryDirectory() as tmp:
    t = Path(tmp)
    (t / 'driver.cpp').write_text(DRIVER, encoding='utf-8')
    r = subprocess.run(['c++', '-std=c++17', '-O1', '-Wall', '-Wextra', '-Werror',
                        '-fsanitize=address,undefined', '-I', str(header.parent),
                        str(t / 'driver.cpp'), '-o', str(t / 'driver')], capture_output=True, text=True)
    check(r.returncode == 0, 'the helper compiles on the host' + ('' if r.returncode == 0 else ': ' + r.stderr))
    if r.returncode == 0:
        r = subprocess.run([str(t / 'driver')], capture_output=True, text=True)
        sys.stdout.write(r.stdout)
        check(r.returncode == 0, 'helper cases')

sys.exit(1 if failures else 0)
