#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""The write lock's record of return addresses (FEX WritePriorityMutex.h, IosWalkFrameRecords) stays on its stack.

Teardown on 0.2.225 died at start in this walk: the frame chain ended exactly at StackBase and StackBase + 8 was read.
Cuts the walk out of the source, runs it on a mapping whose next page has no access. Exit 1 on any FAIL."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / "FEX/FEXCore/include/FEXCore/Utils/WritePriorityMutex.h").read_text()
failures = []


def check(what, cond):
    print(("PASS: " if cond else "FAIL: ") + what)
    if not cond:
        failures.append(what)


a = src.index("  static void IosWalkFrameRecords(")
walk = src[a:src.index("\n  }\n", a) + 5]
caller = src[src.index("  static void IosFrameReturnAddresses("):]
caller = caller[:caller.index("\n  }\n")]
check("the lock's walk goes through the bounded one unless env MADEIRA_FEXLOCK_WALK_BOUND = 0 (off line: unbounded as before)",
      "IosWalkFrameRecords(Fp, IosWalkBoundOn() ? IosStackEnd(Fp) : ~0ull, Ra);" in caller and 'getenv("MADEIRA_FEXLOCK_WALK_BOUND")' in src and "return !(E && E[0] == '0' && !E[1]);" in src)
cxx = os.environ.get("CXX") or shutil.which("c++") or shutil.which("clang++") or shutil.which("g++")
if not cxx:
    print("SKIP: no C++ compiler for the behaviour part")
else:
    prog = r"""
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sys/mman.h>
#include <unistd.h>
""" + walk + r"""
int main(int c, char** v) {
  const size_t P = sysconf(_SC_PAGESIZE);
  auto* M = static_cast<unsigned char*>(mmap(nullptr, 2 * P, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0));
  mprotect(M + P, P, PROT_NONE);
  const uint64_t Top = reinterpret_cast<uint64_t>(M + P);   // StackBase
  auto Put = [](uint64_t At, uint64_t Next, uint64_t Ra) { uint64_t R[2] {Next, Ra}; memcpy(reinterpret_cast<void*>(At), R, 16); };
  uint64_t Ra[4] {}, End = Top;
  const int Mode = atoi(v[1]);
  Put(Top - 0x200, Top - 0x100, 1);
  Put(Top - 0x100, Mode == 0 ? Top : Mode == 1 ? Top - 16 : 0x41414141, 2);
  Put(Top - 16, 0, 3);
  if (Mode == 3) End = 0;
  IosWalkFrameRecords(Top - 0x200, End, Ra);
  printf("%d %d %d %d\n", (int)Ra[0], (int)Ra[1], (int)Ra[2], (int)Ra[3]);
}
"""
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / "w.cpp").write_text(prog)
        b = subprocess.run([cxx, "-std=c++20", "-O1", "-o", d + "/w", d + "/w.cpp"], capture_output=True, text=True)
        check("the walk compiles on the host" + (": " + b.stderr[-800:] if b.returncode else ""), b.returncode == 0)
        if b.returncode == 0:
            def out(m):
                r = subprocess.run([d + "/w", str(m)], capture_output=True, text=True, timeout=60)
                return (r.returncode, r.stdout.strip())
            check("a chain that ends exactly at StackBase stops there (Teardown's case)", out(0) == (0, "1 2 0 0"))
            check("the last whole record below StackBase is still read", out(1) == (0, "1 2 3 0"))
            check("a link that is not on the stack is not followed", out(2) == (0, "1 2 0 0"))
            check("on an unknown stack only the first record is read", out(3) == (0, "1 0 0 0"))
if failures:
    print(f"\n{len(failures)} check(s) failed")
    sys.exit(1)
print("\nall checks passed")
