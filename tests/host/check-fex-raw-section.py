#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""fex-raw-section (FEX, InvalidationTracker.cpp): the code section of a very old DLL counts as code.

Old linkers leave a section's VirtualSize 0; the loader then maps SizeOfRawData bytes. The translator took such a section
as empty, so the first call into it was refused. Runs the production section loop on a made-up header.
"""
from pathlib import Path
import os, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'FEX/Source/Windows/Common/InvalidationTracker.cpp').read_text()
a = src.index('  uint64_t LastExecutableSectionEnd = 0;')
loop = src[a:src.index('\n  }\n', src.index('for (auto* Section = SectionsBegin', a)) + 5]
code = r'''
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <string_view>
#define IMAGE_SCN_MEM_EXECUTE 0x20000000u
#define IMAGE_SCN_MEM_WRITE 0x80000000u
namespace LogMan::Msg { template<class... A> void EFmt(A&&...) {} template<class... A> void DFmt(A&&...) {} }
struct Sec { struct { uint32_t VirtualSize; } Misc; uint32_t VirtualAddress, SizeOfRawData, Characteristics; };
struct Range { uint64_t Offset, End; };
struct List { const char* Name; void Insert(Range R) { printf("%s %llx-%llx;", Name, (long long)R.Offset, (long long)R.End); } };
struct Tracker { std::mutex IntervalsLock; List XIntervals {"X"}, RWXIntervals {"RWX"};
void Map(Sec* SectionsBegin, Sec* SectionsEnd, uint64_t Address, std::string_view Name = "a") {
''' + loop + r'''
  printf("end %llx", (long long)LastExecutableSectionEnd);
} };
int main() {
  Sec S[] = {{{0}, 0x1000, 0x2200, 0x20000000u}, {{0x123}, 0x4000, 0x200, 0xa0000000u}, {{0}, 0x5000, 0x400, 0xa0000000u}, {{0}, 0x6000, 0x400, 0x40000000u}};
  Tracker T; T.Map(S, S + 4, 0x10000);
}'''
failures = 0
with tempfile.TemporaryDirectory() as d:
    c, exe = Path(d, 't.cpp'), str(Path(d, 't'))
    c.write_text(code)
    subprocess.run(['c++', '-std=c++20', '-o', exe, str(c)], check=True)
    for env, want, what in (
            ({}, 'X 11000-13200;X 14000-14123;RWX 14000-14123;X 15000-15400;RWX 15000-15400;end 15400', 'a section without a size counts with its size in the file'),
            ({'MADEIRA_FEX_SMALL_REPAIRS': '0'}, 'X 11000-11000;X 14000-14123;RWX 14000-14123;X 15000-15000;RWX 15000-15000;end 15000', 'MADEIRA_FEX_SMALL_REPAIRS=0: as before')):
        out = subprocess.run([exe], capture_output=True, text=True, env={**os.environ, **env}).stdout
        print(('ok   ' if out == want else 'FAIL ') + what + ('' if out == want else ': ' + out))
        failures += out != want
sys.exit(bool(failures))
