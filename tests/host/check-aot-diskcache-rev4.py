#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""[aot-diskcache rev 4] a saved block gets this launch's TEB slot offset.

Compiles DiskCacheTsd.h (from the FEX tree, or out of build/fex-patches/0075 when the patch is not applied yet) and
runs it on the instructions of the block that crashed RE Requiem on build 203 (d53bd068 927df108 f944a508), then checks
that the cache uses it on load and on store, and that the offset is no longer part of the cache's file name.
"""
import shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = 'FEXCore/Source/Interface/Core/'
patch = (ROOT / 'build/fex-patches/0075-fexcore-aot-diskcache-rev4.patch').read_text()
failures = 0

def check(cond, text):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + text)
    if not cond: failures += 1

def added(name):
    part = patch.split('+++ b/' + CORE + name + '\n', 1)[1].split('\ndiff --git ', 1)[0]
    return '\n'.join(l[1:] for l in part.split('\n') if l.startswith('+')) + '\n'

header = ROOT / 'FEX' / CORE / 'DiskCacheTsd.h'
text = header.read_text() if header.exists() else added('DiskCacheTsd.h')
cache = added('DiskCache.cpp')
MAIN = r"""
#include "DiskCacheTsd.h"
#include <cstdio>
#include <vector>
using namespace FEXCore::DiskCache::TebTsd;
static int bad; 
#define CHECK(x) do { if (!(x)) { printf("FAIL line %d: %s\n", __LINE__, #x); bad++; } } while (0)
int main() {
  auto B = [](std::vector<uint32_t>& v) { return reinterpret_cast<uint8_t*>(v.data()); };
  std::vector<uint32_t> v {0xd503201f, 0xd53bd068, 0x927df108, 0xf944a508, 0xf94bc508, 0xd53bd070, 0x927df210, 0xf944a610, 0xd65f03c0};
  auto orig = v; size_t n = v.size() * 4;
  CHECK(AllReadsUse(B(v), n, 0x948)); CHECK(!AllReadsUse(B(v), n, 0x928));
  CHECK(Rebase(B(v), n, 0x928));
  CHECK(v[3] == 0xf9449508 && v[7] == 0xf9449610); CHECK(AllReadsUse(B(v), n, 0x928));
  for (size_t i = 0; i < v.size(); i++) if (i != 3 && i != 7) CHECK(v[i] == orig[i]); // the CPU-area load after it is not touched
  for (uint32_t o = 8; o <= 4095 * 8; o += 8) { CHECK(Rebase(B(v), n, o)); CHECK(AllReadsUse(B(v), n, o)); }
  CHECK(Rebase(B(v), n, 0x948)); CHECK(v == orig);
  CHECK(!Rebase(B(v), n, 0)); CHECK(!Rebase(B(v), n, 0x94c)); CHECK(!Rebase(B(v), n, 0x8000)); CHECK(v == orig);
  std::vector<uint32_t> cpu {0xd53bd068, 0x92400908, 0xf944a508}; auto c0 = cpu;       // CPU-number read: no and #~7
  CHECK(AllReadsUse(B(cpu), 12, 0x928)); CHECK(Rebase(B(cpu), 12, 0x928)); CHECK(cpu == c0);
  std::vector<uint32_t> odd {0xd53bd068, 0x927df108, 0xf944a509};                       // loads into another register: refuse
  CHECK(!AllReadsUse(B(odd), 12, 0x948)); CHECK(!Rebase(B(odd), 12, 0x928));
  std::vector<uint32_t> cut {0xd53bd068, 0x927df108}; CHECK(Rebase(B(cut), 8, 0x928)); CHECK(Rebase(B(cut), 0, 0x928));
  printf(bad ? "%d FAILED\n" : "all ok\n", bad); return bad != 0;
}
"""
cxx = shutil.which('clang++') or shutil.which('g++')
check(bool(cxx), 'a C++ compiler is there')
if cxx:
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / 'DiskCacheTsd.h').write_text(text)
        (Path(d) / 'm.cpp').write_text(MAIN)
        r = subprocess.run([cxx, '-std=c++20', '-Wall', '-Wno-format-security', d + '/m.cpp', '-o', d + '/m'], capture_output=True, text=True)
        check(r.returncode == 0, 'DiskCacheTsd.h compiles alone ' + r.stderr[:600])
        if r.returncode == 0:
            r = subprocess.run([d + '/m'], capture_output=True, text=True)
            check(r.returncode == 0, 'every offset is written into every TEB read, and nothing else changes: ' + r.stdout.strip())
check('TebTsd::Rebase(HitData.HostCode.data()' in cache, 'a loaded block gets the offset before it is handed out')
check('TebTsd::AllReadsUse(CompiledCode.BlockBegin' in cache, 'a block with another kind of read is not saved')
check('+        char TsdLine' not in patch and '-        snprintf(TsdLine' in patch, 'the offset no longer picks the cache file')
sys.exit(1 if failures else 0)
