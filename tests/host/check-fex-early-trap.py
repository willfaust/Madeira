#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""fex-early-trap (FEX, Frontend.cpp and Core.cpp): the write trap of a code page is set before its code is read.

It was set after the block had been decoded and compiled. A write another thread made in between raised no fault, so the
block made from the old bytes stayed. Runs the production decoder functions against a page whose bytes change at the last
moment before the trap is set, and checks the order of the steps in the compiler.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
failures = []

def check(cond, what):
    print(('ok   ' if cond else 'FAIL ') + what)
    if not cond:
        failures.append(what)

def fn(src, name):
    i = src.index('void ' + name + '(')
    return src[i:src.index('\n}', i) + 2] + '\n'


def run(code, env=None):
    with tempfile.TemporaryDirectory() as d:
        c, exe = Path(d, 't.cpp'), str(Path(d, 't'))
        c.write_text(code)
        r = subprocess.run(['c++', '-std=c++20', '-w', '-O1', '-o', exe, str(c)], capture_output=True, text=True)
        if r.returncode:
            return 'BUILD ' + r.stderr[-1500:]
        return subprocess.run([exe], capture_output=True, text=True, timeout=60, env={**os.environ, **(env or {})}).stdout.strip()


base = root / 'FEX/FEXCore/Source/Interface/Core'
front, core = (base / 'Frontend.cpp').read_text(), (base / 'Core.cpp').read_text()

inner = core[core.index('uintptr_t ContextImpl::CompileBlockInner('):] if 'uintptr_t ContextImpl::CompileBlockInner(' in core else core
steps = ['TrapPagesBeforeDecoding();', 'DiskCache.Lookup(', '= CompileCode(Thread, GuestRIP, MaxInst)']
at = [inner.find(s) for s in steps]
check(-1 not in at and at == sorted(at), 'the trap comes before the disk cache reads the code and before the compile')
check(re.search(r'if \(!IosUnpublished\)\s*#endif\s*\{\s*Thread->FrontendDecoder->TrapPagesBeforeDecoding', inner) is not None,
      'a compile that may take no lock leaves the traps alone')
loop = front[front.index('void Decoder::DecodeInstructionsAt' if 'void Decoder::DecodeInstructionsAt' in front else 'void Decoder::DecodeLoop'):]
loop = loop[:loop.index('BlockIt->BlockStatus = DecodeInstruction(OpAddress);')]
check(loop.count('AddCodePage(CurrentCodePage);') == 2, 'a page the block runs on into is trapped before it is read')
check(core.count('TrappedBeforeDecoding(CodePage)') == 2, 'a page is not protected twice')

if 'void Decoder::AddCodePage' in front:
    code = r'''
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <set>
namespace fextl { using std::set; }
namespace FEXCore::Utils { constexpr uint64_t FEX_PAGE_SIZE = 4096; }
unsigned char Code[3] = {1, 1, 1}; bool Trapped[3]; int Marks;
bool Published[3];
struct ThreadT;
struct Handler { void MarkGuestExecutableRange(ThreadT*, uint64_t Page, uint64_t) {
  Code[Page >> 12] = 2;                 /* the other thread, just before the trap: no fault */
  Trapped[Page >> 12] = true; Marks++; } } H;
struct Lookup { bool PageHasCode(uint64_t Page) { return Published[Page >> 12]; } } L;
struct ThreadT { Lookup* LookupCache = &L; } Th;
struct Ctx { Handler* SyscallHandler = &H; } C;
struct Decoder {
  ThreadT* Thread = &Th; Ctx* CTX = &C;
  struct { fextl::set<uint64_t> CodePages; } BlockInfo;
  bool EarlyTrap {}; fextl::set<uint64_t> EarlyTrapPages; uint64_t CurrentCodePage = 0;
  void TrapPagesBeforeDecoding(); void AddCodePage(uint64_t Page);
  bool TrappedBeforeDecoding(uint64_t Page) const { return EarlyTrapPages.contains(Page); }
};
''' + fn(front, 'Decoder::TrapPagesBeforeDecoding') + fn(front, 'Decoder::AddCodePage') + r'''
int main() {
  Published[2] = Trapped[2] = true;
  Decoder D; D.BlockInfo.CodePages = {0};
  D.TrapPagesBeforeDecoding();
  int a = Code[0]; D.AddCodePage(0x1000); int b = Code[1]; D.AddCodePage(0x2000); D.AddCodePage(0x1000);
  for (uint64_t P : D.BlockInfo.CodePages) if (!Published[P >> 12] && !D.TrappedBeforeDecoding(P)) H.MarkGuestExecutableRange(&Th, P, 4096);
  printf("decoded %d %d, now %d %d, trapped %d %d, marks %d, pages %d\n", a, b, Code[0], Code[1], Trapped[0], Trapped[1], Marks, (int)D.BlockInfo.CodePages.size());
}'''
    out = run(code)
    check(out == 'decoded 2 2, now 2 2, trapped 1 1, marks 2, pages 3', 'the block is made from the changed code: ' + out)
    out = run(code, {'MADEIRA_FEX_EARLY_TRAP': '0'})
    check(out == 'decoded 1 1, now 2 2, trapped 1 1, marks 2, pages 3', 'MADEIRA_FEX_EARLY_TRAP=0: as before: ' + out)

sys.exit(bool(failures))
