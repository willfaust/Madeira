#!/usr/bin/env python3
"""list-growth: the list a shader is read into (dxmt/src/airconv/packed_variant_list.hpp) grows by half, not by 1 KB.
Builds the real header on the host, fills it with 20,000 mixed records and counts the copies, on and off."""
import os, pathlib, shutil, subprocess, sys, tempfile

SRC = pathlib.Path(__file__).resolve().parents[2] / "dxmt/src/airconv"
MAIN = r"""
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <limits>
#include <type_traits>
#include <variant>
static size_t copies;
static void *counted(size_t n) { copies++; return std::malloc(n); }
namespace std { using ::counted; }
#define malloc counted
#include "packed_variant_list.hpp"
#undef malloc
struct A { int a[3]; };
struct B { double d; int x[9]; };
int main() {
    dxmt::PackedVariantList<A, B> list;
    uint64_t in = 1, out = 1, count = 0;
    for (int i = 0; i < 20000; i++) {
        if (i % 3) { list.push_back(A{{i, i + 1, i + 2}}); in = in * 31 + i + 2; }
        else { list.push_back(B{i * .5, {i}}); in = in * 31 + i * 7; }
    }
    list.for_each([&](const auto &v) {
        count++;
        if constexpr (sizeof(v) == sizeof(A)) out = out * 31 + v.a[2];
        else out = out * 31 + v.x[0] * 7;
    });
    printf("%d %zu\n", in == out && count == 20000, copies);
}
"""
cxx = next((c for c in ("clang++", "g++") if shutil.which(c)), None)
if not cxx:
    sys.exit("FAIL: no C++ compiler")
with tempfile.TemporaryDirectory() as t:
    t = pathlib.Path(t)
    (t / "main.cpp").write_text(MAIN)
    r = subprocess.run([cxx, "-std=c++20", "-w", "-O1", f"-I{SRC}", str(t / "main.cpp"), "-o", str(t / "m")], capture_output=True, text=True)
    if r.returncode:
        sys.exit(r.stderr[:2000] + "\nFAIL: the header builds on the host")
    base = {k: v for k, v in os.environ.items() if k != "MADEIRA_DXMT_LIST_GROWTH"}
    run = lambda **e: [int(x) for x in subprocess.run([str(t / "m")], env={**base, **e}, capture_output=True, text=True, check=True).stdout.split()]
    on, off = run(), run(MADEIRA_DXMT_LIST_GROWTH="0")
print("copies: on", on[1], "off", off[1])
ok = on[0] == off[0] == 1 and on[1] < 40 and off[1] > 400
print("PASS: list-growth: same records in the same order, far fewer copies" if ok else "FAIL: list-growth")
sys.exit(not ok)
