#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""vex-unasked (FEX): with AVX off, a 64-bit game's AVX instructions run while CPUID still says there is no AVX.

Always: the real switch block of CPUFeatures.cpp and the real table choice of Frontend.cpp, compiled and asked for
every case. With FEX_TEST_RUNNER = a TestHarnessRunner built with VEXTEST (see fix vex-unasked/README.md) also
tests/host/fex/vex-unasked.asm, the instructions that stopped SILENT HILL 2 and Unity games.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
cpu = (root / 'FEX/Source/Windows/Common/CPUFeatures.cpp').read_text(encoding='utf-8')
front = (root / 'FEX/FEXCore/Source/Interface/Core/Frontend.cpp').read_text(encoding='utf-8')
feat = (root / 'FEX/FEXCore/include/FEXCore/Core/HostFeatures.h').read_text(encoding='utf-8')
cpuid = (root / 'FEX/FEXCore/Source/Interface/Core/CPUID.cpp').read_text(encoding='utf-8')

a = cpu.index('  if (const char* Avx = getenv("MADEIRA_FEX_AVX");')
switch = cpu[a:cpu.index('  return HostFeatures;', a)]
b = front.index('  if (CTX->HostFeatures.SupportsAVX() && CTX->HostFeatures.SupportsSVE256()) {')
choice = front[b:front.index('\n}\n', b)]
c = feat.index('  struct ProcessFeaturesHash {')
bits = feat[c:feat.index('static_assert(sizeof(ProcessFeaturesHash) == 1);', c)]
runs = 'bool RunsUnaskedVEX() const { return ProcessFeatures.RunsUnaskedVEX; }' if 'RunsUnaskedVEX :' in bits else ''

prog = r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
namespace LogMan::Msg { template<class... A> void IFmt(const char*, A...) {} }
namespace FEXCore {
struct HostFeatures {
  enum class HostTypeEnum : uint8_t { Linux, Wow64, Arm64ec };
''' + bits + r'''
  static_assert(sizeof(ProcessFeaturesHash) == 1);
  ProcessFeaturesHash ProcessFeatures {};
  bool SupportsAES = true, SupportsAES256 = false;
  bool SupportsAVX() const { return ProcessFeatures.SupportsAVX; }
  bool SupportsSVE256() const { return ProcessFeatures.SupportsSVE256; }
  ''' + runs + r'''
};
namespace X86Tables { int VEXTableOps, VEXTableGroupOps, VEXTableOps_AVX128, VEXTableGroupOps_AVX128; }
}
static FEXCore::HostFeatures ask(FEXCore::HostFeatures::HostTypeEnum HostType, const char* avx, const char* off) {
  FEXCore::HostFeatures HostFeatures;
  avx ? setenv("MADEIRA_FEX_AVX", avx, 1) : unsetenv("MADEIRA_FEX_AVX");
  off ? setenv("MADEIRA_FEX_VEX_UNASKED", off, 1) : unsetenv("MADEIRA_FEX_VEX_UNASKED");
''' + switch + r'''
  return HostFeatures;
}
static int* table(FEXCore::HostFeatures F) {
  struct { FEXCore::HostFeatures HostFeatures; } C {F}, *CTX = &C;
  int *VEXTable = nullptr, *VEXTableGroup = nullptr;
''' + choice + r'''
  assert(!VEXTable == !VEXTableGroup);
  return VEXTable;
}
int main() {
  using H = FEXCore::HostFeatures::HostTypeEnum;
  int* T = &FEXCore::X86Tables::VEXTableOps_AVX128;
  auto F = ask(H::Arm64ec, nullptr, nullptr);
  assert(!F.SupportsAVX() && table(F) == T);   /* runs, and CPUID (from SupportsAVX) still says no */
  F = ask(H::Arm64ec, "0", nullptr); assert(!F.SupportsAVX() && table(F) == T);
  F = ask(H::Arm64ec, nullptr, "0"); assert(!F.SupportsAVX() && !table(F));   /* off: as before */
  F = ask(H::Arm64ec, "1", nullptr); assert(F.SupportsAVX() && table(F) == T);
  F = ask(H::Arm64ec, "2", "0"); assert(F.SupportsAVX() && table(F) == T);
  F = ask(H::Wow64, nullptr, nullptr); assert(!F.SupportsAVX() && !table(F));  /* 32-bit games: unchanged */
  puts("ok   the switch and the table choice, 6 cases");
}
'''
# CPUID, XCR0 and the features Windows reports come from SupportsAVX alone
m = re.search(r'void CPUIDEmu::SetupFeatures\(\) \{\n  if \(CTX->HostFeatures\.SupportsAVX\(\)\) \{', cpuid)
assert m and 'RunsUnaskedVEX' not in cpuid, 'CPUID must not look at RunsUnaskedVEX'
with tempfile.TemporaryDirectory() as d:
    src = Path(d) / 't.cpp'
    src.write_text(prog)
    subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++20', '-Wall', '-o', d + '/t', str(src)], check=True)
    if subprocess.run([d + '/t']).returncode:
        sys.exit('FAIL')
    runner = os.environ.get('FEX_TEST_RUNNER')
    if runner:
        asm = root / 'tests/host/fex/vex-unasked.asm'
        (Path(d) / 'x.asm').write_text('BITS 64\n' + asm.read_text() + '\nret\n')
        subprocess.run(['nasm', d + '/x.asm', '-o', d + '/x.bin'], check=True)
        subprocess.run([sys.executable, str(root / 'FEX/Scripts/json_asm_config_parse.py'), str(asm), d + '/x.cfg'], check=True)
        for mode, want in (('1', True), ('0', False)):
            r = subprocess.run([runner, d + '/x.bin', d + '/x.cfg'], capture_output=True, env=dict(os.environ, VEXTEST=mode, FEX_SILENTLOG='0'))
            if (b'Passed? Yes' in r.stdout + r.stderr) != want:
                sys.exit(f'FAIL vex-unasked.asm, mode {mode}')
        print('ok   vex-unasked.asm runs with the switch on and stops with it off')
print('PASS')
