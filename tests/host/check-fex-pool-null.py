#!/usr/bin/env python3
"""Host check for fex-pool-null: compiles the real ThreadPoolAllocator.h against small stand-ins and fills its memory area.

usage: check-fex-pool-null.py [<Madeira checkout>] [--cxx clang++]
With a checkout named it passes on a tree with the patch and fails on one without it. In a plain run it looks at its own
checkout and prints SKIP when the fix is not in the FEX there (FEX patches are applied by the build).
"""
import argparse, os, shutil, subprocess, sys, tempfile
ap = argparse.ArgumentParser()
ap.add_argument("tree", nargs="?")
ap.add_argument("--cxx", default=shutil.which("clang++") or "c++")
a = ap.parse_args()
plain = a.tree is None
if plain: a.tree = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
hdr = os.path.join(a.tree, "FEX/FEXCore/include/FEXCore/Utils/ThreadPoolAllocator.h")
if plain and not (os.path.exists(hdr) and "MADEIRA_FEX_POOL_NULL" in open(hdr).read()):
    print("SKIP: fex-pool-null is not in the FEX of this checkout"); sys.exit(0)
STUB = {
"FEXCore/Utils/Allocator.h": """#pragma once
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <set>
namespace FEXCore::Allocator {
inline size_t Limit = 0, Used = 0;
inline int NullTouched = 0;
struct FEXAllocOperators {};
enum class ProtectOptions { None };
inline void* VirtualAlloc(size_t S) { if (Used + S > Limit) return nullptr; Used += S; return ::malloc(S); }
inline void VirtualFree(void* P, size_t S) { if (!P) { ++NullTouched; return; } Used -= S; ::free(P); }
inline void VirtualDontNeed(void* P, size_t) { if (!P) ++NullTouched; }
inline void VirtualName(const char*, void* P, size_t) { if (!P) ++NullTouched; }
inline bool VirtualProtect(void* P, size_t, ProtectOptions) { if (reinterpret_cast<uintptr_t>(P) < 0x100000 || !P) { ++NullTouched; return false; } return true; }
inline void* malloc(size_t S) { return ::malloc(S); }
inline void free(void* P) { ::free(P); }
}
""",
"FEXCore/Utils/LogManager.h": """#pragma once
#define LOGMAN_THROW_A_FMT(...) do {} while (0)
namespace LogMan::Msg { inline int Lines = 0; template<typename... A> void EFmt(const char*, A...) { ++Lines; } }
""",
"FEXCore/Utils/MathUtils.h": "#pragma once\n#include <cstdint>\ninline uint64_t AlignDown(uint64_t V, uint64_t S) { return V & ~(S - 1); }\n",
"FEXCore/Utils/TypeDefines.h": "#pragma once\n#include <cstddef>\nnamespace FEXCore::Utils { constexpr size_t FEX_PAGE_SIZE = 4096; }\n",
"FEXCore/fextl/list.h": "#pragma once\n#include <list>\nnamespace fextl { template<typename T> using list = std::list<T>; }\n",
}
T = """#include <ThreadPoolAllocator.h>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>
using namespace FEXCore; using namespace FEXCore::Utils;
template<typename P> using Buf = PoolBufferWithTimedRetirement<P, 5000, 500>;
static int Bad = 0;
static void Want(bool C, const char* N) { std::printf("%s %s\\n", C ? "ok  " : "FAIL", N); Bad += !C; }
template<typename Pool> static void Run(const char* Name) {
  constexpr size_t S = 1 << 20;
  std::printf("-- %s\\n", Name);
  Allocator::Used = 0; Allocator::NullTouched = 0; Allocator::Limit = 2 * S;
  {
    Pool P {"x"};
    Buf<uint8_t*> A {P, S}, B {P, S}, C {P, S};
    auto* a = A.ReownOrClaimBuffer(); auto* b = B.ReownOrClaimBuffer();
    Want(a && b, "two buffers fit");
    a[0] = 1; b[0] = 2;
    Want(C.ReownOrClaimBuffer() == nullptr, "third claim reports failure");
    Want(Allocator::NullTouched == 0, "no work done on an empty pointer");
    C.DelayedDisownBuffer(); C.UnclaimBuffer();
    Want(a[0] == 1 && b[0] == 2, "buffers in use were left alone");
    A.DelayedDisownBuffer();
    auto* c = C.ReownOrClaimBuffer();
    Want(c != nullptr, "an idle buffer is given back for the next claim");
    if (c) c[0] = 3;
    Want(A.ReownOrClaimBuffer() == nullptr, "its old owner sees that it is gone");
    Allocator::Limit = 3 * S;
    a = A.ReownOrClaimBuffer();
    Want(a != nullptr, "and gets a new one once there is room");
    if (a) a[0] = 4;
    Want(b[0] == 2, "other buffer intact");
  }
  Want(Allocator::Used == 0 && Allocator::NullTouched == 0, "everything freed once");
}
int main(int argc, char**) {
  Run<PooledAllocatorVirtual>("plain pool"); Run<PooledAllocatorVirtualWithGuard>("pool with guard page");
  constexpr size_t S = 1 << 14;
  Allocator::Used = 0; Allocator::NullTouched = 0; Allocator::Limit = 5 * S;
  std::atomic<int> Clash {0}, Got {0};
  {
    PooledAllocatorVirtual P {"t"};
    std::vector<std::thread> Ts;
    for (int t = 1; t <= 8; ++t) Ts.emplace_back([&, t] {
      Buf<uint8_t*> B {P, S};
      for (int i = 0; i < 20000; ++i) {
        auto* p = B.ReownOrClaimBuffer();
        if (!p) continue;
        ++Got; memset(p, t, 64);
        for (int k = 0; k < 64; ++k) if (p[k] != t) ++Clash;
        B.DelayedDisownBuffer();
      }
    });
    for (auto& t : Ts) t.join();
  }
  Want(Clash == 0 && Got > 0, "8 threads, room for 5: nobody shares a buffer");
  Want(Allocator::Used == 0 && Allocator::NullTouched == 0, "8 threads: everything freed once");
  std::printf(Bad ? "FAIL (%d)\\n" : "PASS\\n", Bad);
  return Bad != 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    for n, t in STUB.items():
        p = os.path.join(d, n); os.makedirs(os.path.dirname(p), exist_ok=True); open(p, "w").write(t)
    # Used is a plain counter: every VirtualAlloc/VirtualFree call is made under the pool's own lock
    open(os.path.join(d, "ThreadPoolAllocator.h"), "w").write(open(hdr).read())
    open(os.path.join(d, "t.cpp"), "w").write(T)
    exe = os.path.join(d, "t")
    r = subprocess.run([a.cxx, "-std=c++20", "-O1", "-g", "-pthread", "-I", d, os.path.join(d, "t.cpp"), "-o", exe])
    if r.returncode: sys.exit("compile failed")
    sys.exit(subprocess.run([exe], timeout=120).returncode)
