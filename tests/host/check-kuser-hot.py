#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_FEX_KUSER_INLINE = 2 ([kuser-hot]).

Runs ios_kuser_hot_note (build/ntdll-unix/signal_arm64_ios.c) together with the page table of FEXCore's
OpcodeDispatcher.cpp and MadeiraKuserHotPoll of the ARM64EC Module.cpp, all cut out of the source: a page that
keeps faulting is handed over once and flushed once, with eight threads polling at the same time, a rare one is not,
and nothing happens with the switch at 0, 1 or unset.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
rd = lambda p: (root / p).read_text(encoding='utf-8').replace('\r\n', '\n')
unix = rd('build/ntdll-unix/signal_arm64_ios.c')
disp = rd('FEX/FEXCore/Source/Interface/Core/OpcodeDispatcher.cpp')
mod = rd('FEX/Source/Windows/ARM64EC/Module.cpp')
core = rd('FEX/FEXCore/Source/Interface/Core/Core.cpp')
cut = lambda s, a, b: s[s.index(a):s.index(b, s.index(a))]
note = cut(unix, 'static struct { volatile uint64_t count; volatile uint64_t page[1024]; } ios_kuser_hot;',
           'static int ios_subfloor_service( ucontext_t *ctx, void *fault_addr, const char *via, void *peb )\n{')
table = cut(disp, 'static constexpr uint32_t KuserHotSlots', 'static bool MadeiraKuserHotFunction(')
poll = cut(mod, 'void MadeiraKuserHotPoll() {\n', 'void BTCpu64FlushInstructionCache(const void* Address, SIZE_T Size) {\n')
# A saved translation of such a page is neither used nor made: it lacks the test, or holds this launch's address.
assert 'std::ranges::any_of(Hit->GuestPages, [](uint64_t Page) { return MadeiraKuserHotPage(Page); })' in core
assert 'if (DiskCacheGuestCodeKey && !KuserHotBlock) {' in core
assert '|| MadeiraKuserHotFunction(Blocks))) {' in disp
assert "if (!is_write && via && via[0] == 'm' && (addr & ~0xfffULL) == 0x7ffe0000ULL) ios_kuser_hot_note( ctx );" in unix
assert 'MadeiraKuserHotPoll();\n  }' in mod
cprog = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef struct { uint64_t x[31], pc; } ucontext_t;
#define REGn_sig(n, c) ((c)->x[n])
#define PC_sig(c) ((c)->pc)
typedef uint64_t mach_vm_address_t, mach_vm_size_t;
#define KERN_SUCCESS 0
static int mach_task_self(void) { return 0; }
static int mach_vm_read_overwrite( int t, uint64_t a, uint64_t n, uint64_t d, uint64_t *g )
{ uint64_t v = 0x140000000ULL; memcpy( (void *)(uintptr_t)d, &v, 8 ); *g = n; return 0; }
uint64_t ios_native_rip_from_hostpc( uint64_t b, uint64_t pc, const char **why ) { return pc; }
''' + note + r'''
void fault( uint64_t rip ) { ucontext_t c; memset( &c, 0, sizeof(c) ); c.x[28] = 0x7000000000ULL; c.pc = rip; ios_kuser_hot_note( &c ); }
uint64_t handed( void ) { return ios_kuser_hot.count; }
'''
xprog = r'''
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <mutex>
#include <thread>
#include <vector>
namespace LogMan::Msg { template<class... A> void EFmt(A...) {} }
extern "C" void fault(uint64_t); extern "C" uint64_t handed(void);
static std::mutex M; static std::map<uint64_t, int> Flushed;
static void BTCpu64FlushInstructionCache(const void* A, size_t) { std::lock_guard L(M); Flushed[(uint64_t)A]++; }
static void* InvalidationTracker = (void*)1;
struct Mx { bool IosHeldExclusiveByThisThread() { return false; } };
struct C { Mx m; Mx& GetCodeInvalidationMutex() { return m; } } Cc; static C* CTX = &Cc;
static bool Held; static bool IosFlushSelfHoldsCodeLock() { return Held; }
namespace FEXCore::Utils { struct WritePriorityMutex { static bool IosEmissionLocksHeldBySelf() { return false; } }; }
''' + table + poll + r'''
int main(int argc, char** argv) {
  const bool On = argc > 1;
  MadeiraKuserHotPoll();
  std::atomic<bool> Stop {false};
  std::vector<std::thread> T;
  for (int i = 0; i < 8; i++) T.emplace_back([&] { while (!Stop) { MadeiraKuserHotPoll(); std::this_thread::yield(); } });
  for (int i = 0; i < 400000; i++) fault(0x150000000ull + (uint64_t)(i / 8 % 300) * 0x1000 + (i & 0xff0));
  for (int i = 0; i < 64; i++) fault(0x190000000ull);     // rare: 64 faults, 8 of them looked at
  Stop = true; for (auto& t : T) t.join();
  Held = true; for (int i = 0; i < 4096; i++) fault(0x1a0000000ull);
  MadeiraKuserHotPoll();
  if (Flushed.count(0x1a0000000ull)) { puts("flushed while a lock was held"); return 1; }
  Held = false; MadeiraKuserHotPoll();
  if (!On) { if (Flushed.empty() && !handed()) return 0; puts("ran with the switch off"); return 1; }
  if (Flushed.size() != 301) { printf("%zu pages, 301 expected\n", Flushed.size()); return 1; }
  for (auto& [P, N] : Flushed) if (N != 1 || !MadeiraKuserHotPage(P + 0x123)) { printf("%llx flushed %d times\n", (unsigned long long)P, N); return 1; }
  if (MadeiraKuserHotPage(0x190000000ull) || MadeiraKuserHotPage(0x150000000ull - 1) || MadeiraKuserHotAdd(0x150000000ull)) { puts("wrong page"); return 1; }
  int Added = 0; for (uint64_t i = 1; i < 10000; i++) Added += MadeiraKuserHotAdd(0x200000000ull + i * 0x1000);
  if (Added != 2048 - 301 || MadeiraKuserHotPage(0x7000000000ull)) { printf("table limit: %d\n", Added); return 1; }
  return 0;
}
'''
cc, cxx = shutil.which('clang') or shutil.which('gcc'), shutil.which('clang++') or shutil.which('g++')
with tempfile.TemporaryDirectory() as d:
    d = Path(d); (d / 'a.c').write_text(cprog); (d / 'b.cpp').write_text(xprog)
    subprocess.run([cc, '-O1', '-w', '-c', str(d / 'a.c'), '-o', str(d / 'a.o')], check=True)
    subprocess.run([cxx, '-std=c++20', '-O1', '-w', '-pthread', str(d / 'b.cpp'), str(d / 'a.o'), '-o', str(d / 't')], check=True)
    for value, args in ((None, []), ('0', []), ('1', []), ('2', ['on'])):
        env = dict(os.environ); env.pop('MADEIRA_FEX_KUSER_INLINE', None)
        if value is not None: env['MADEIRA_FEX_KUSER_INLINE'] = value
        r = subprocess.run([str(d / 't'), *args], env=env, capture_output=True, text=True, timeout=120)
        if r.returncode: sys.exit(f'FAIL: MADEIRA_FEX_KUSER_INLINE={value}: {r.stdout}{r.stderr} rc={r.returncode}')
print('PASS: kuser-hot: a code page that keeps reading the clock page is translated again once; off, 0 and 1 change nothing')
