#!/usr/bin/env python3
"""env.MADEIRA_EC_VMETA_QUIET_BLOCKS: a covered block with no listed access runs unordered, and only with the switch on.

Takes the block choice and the per-instruction choice out of the shipped Core.cpp and runs them with FEX's own IntervalList."""
import pathlib, re, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
FEX = ROOT / "FEX"
PATCH = ROOT / "build/fex-patches/0118-vmeta-quiet-blocks.patch"
CORE, MODULE = "FEXCore/Source/Interface/Core/Core.cpp", "Source/Windows/ARM64EC/Module.cpp"


def patched():
    """Core.cpp and Module.cpp with 0118 in them, whether or not build/fex-patches/apply.sh has run."""
    if "FEX_MadeiraVmetaQuietBlocks" in (FEX / CORE).read_text(encoding="utf-8"):
        return [(FEX / f).read_text(encoding="utf-8") for f in (CORE, MODULE)]
    with tempfile.TemporaryDirectory() as d:
        for f in re.findall(r"^\+\+\+ b/(.+)$", PATCH.read_text(encoding="utf-8"), re.M):
            (pathlib.Path(d) / f).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(FEX / f, pathlib.Path(d) / f)
        subprocess.run(["patch", "-s", "-p1", "-d", d, "-i", str(PATCH)], check=True)
        return [(pathlib.Path(d) / f).read_text(encoding="utf-8") for f in (CORE, MODULE)]


core, module = patched()
gen = (ROOT / "build/tools/gen-config-catalog.py").read_text(encoding="utf-8")
interval = (ROOT / "FEX/FEXCore/include/FEXCore/Utils/IntervalList.h").read_text(encoding="utf-8")

a = core.index("bool BlockInForceTSOValidRange = false;")
block = core[a:core.index("Thread->OpDispatcher->ResetMetadataLoadOrder", a)]
b = core.index("IR::ForceTSOMode ForceTSO = IR::ForceTSOMode::NoOverride;")
inst = core[b:core.index("Thread->OpDispatcher->SetForceTSO(ForceTSO);", b)]

assert "uint32_t FEX_MadeiraVmetaQuietBlocks = 0;" in core
q = module.index("FEX_MadeiraVmetaQuietBlocks = (VmetaQuiet && VmetaQuiet[0] == '1') ? 1 : 0;")
assert module.index("FEX_MadeiraVmetaLoadFence = (VmetaFence") < q < module.index("FEX_MadeiraVmetaLoadFence = 1;")
assert re.search(r'"env\.MADEIRA_EC_VMETA_QUIET_BLOCKS": \("1", "risky: [^"]*", "exe:BeamNG\.drive\.x64\.exe steam:284160"\)', gen)

src = r'''
#include <atomic>
#include <cassert>
#include <cstdint>
#include <set>
#include <vector>
namespace fextl { template<class T> using vector = std::vector<T>; }
''' + re.sub(r'#include <FEXCore/fextl/vector.h>|#pragma once', '', interval) + r'''
namespace IR { enum class ForceTSOMode { NoOverride, ForceEnabled, ForceDisabled }; }
namespace X86Tables::DecodeFlags { constexpr uint32_t FLAG_FORCE_TSO = 1 << 14; }
namespace LogMan::Msg { template<class... A> void EFmt(A&&...) {} }
static uint32_t FEX_MadeiraVmetaQuietBlocks;
static std::atomic<uint64_t> MadeiraVmetaQuietCount, MadeiraVmetaOutsideCount;
using M = IR::ForceTSOMode;
struct Info { uint32_t Flags; };
static M run(uint64_t entry, uint64_t size, uint64_t InstAddress, uint32_t flags = 0) {
  FEXCore::IntervalList<uint64_t> ForceTSOValidRanges;
  ForceTSOValidRanges.Insert({0x1000, 0x2000});
  std::set<uint64_t> ForceTSOInstructions {0x1100, 0x1900};
  struct { uint64_t Entry, Size; } Block {entry, size};
  Info I {flags}; Info* DecodedInfo = &I;
  ''' + block + r'''
  while (InstForceTSOIt != ForceTSOInstructions.end() && *InstForceTSOIt < InstAddress) ++InstForceTSOIt;
  ''' + inst + r'''
  return ForceTSO;
}
int main() {
  for (uint32_t on : {0u, 1u}) {
    FEX_MadeiraVmetaQuietBlocks = on;
    const M quiet = on ? M::ForceDisabled : M::NoOverride;
    assert(run(0x10f0, 0x40, 0x1100) == M::ForceEnabled);                    // a listed access stays ordered
    assert(run(0x10f0, 0x40, 0x10f8) == M::ForceDisabled);                   // its neighbours as before
    assert(run(0x1200, 0x40, 0x1210) == quiet);                              // covered, nothing listed: the fix
    assert(run(0x1a00, 0x40, 0x1a10) == quiet);                              // behind the last listed access
    assert(run(0x1200, 0x40, 0x1210, 1 << 14) == M::ForceEnabled);           // the decoder's own forced access
    assert(run(0x3000, 0x40, 0x3010) == M::NoOverride);                      // outside the list
    assert(run(0x1ff0, 0x40, 0x1ff8) == M::NoOverride);                      // across the end of a range
    assert(run(0x0ff0, 0x40, 0x1008) == M::NoOverride);                      // across the start of a range
  }
  assert(MadeiraVmetaQuietCount == 3 && MadeiraVmetaOutsideCount == 3);
}
'''
cxx = shutil.which("clang++") or shutil.which("g++") or sys.exit("no C++ compiler")
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d)
    (p / "t.cpp").write_text(src)
    subprocess.run([cxx, "-std=c++20", "-o", p / "t", p / "t.cpp"], check=True)
    subprocess.run([p / "t"], check=True)
print("check-vmeta-quiet-blocks: PASS")
