#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""[codebuf-once] Threads that find FEX's shared code buffer full at the same moment start one new buffer, not one each.

Black Ops III (0.3.13, iPhone18,2): thread 1B4 took the last 16 MB of the JIT pool for a new buffer, thread 134 asked
again at once and got "EXEC ALLOC FAILED even at 0x100000 - JIT pool exhausted". AcquireNewSharedCodeBuffer is taken out
of CPUBackend.cpp and ClearCache out of JIT.cpp, compiled with small stand-ins and run with eight threads.
Usage: check-codebuf-once.py [FEX folder]"""
from pathlib import Path
import shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
fex = Path(sys.argv[1]) if len(sys.argv) > 1 else root / 'FEX'
core = fex / 'FEXCore/Source/Interface/Core'
if not core.is_dir():
    print('SKIP: no FEX checkout'); sys.exit(0)
cpu, jit = (core / 'CPUBackend.cpp').read_text(), (core / 'JIT/JIT.cpp').read_text()
if 'IosCodeBufferOnce' not in cpu:
    print('SKIP: build/fex-patches/apply.sh has not been run on FEX yet (0119-codebuf-once.patch)'); sys.exit(0)
a = cpu.index('  static bool IosCodeBufferOnce() {')
b = cpu.index('  void CPUBackend::RegisterForSignalHandler(', a)
part = cpu[a:b]
i = jit.index('void Arm64JITCore::ClearCache() {')
clear = jit[i:jit.index('\n}\n', i) + 3].replace('Arm64JITCore::', 'CPUBackend::')
code = r'''
#define FEX_IOS_HOST 1
#include <atomic>
#include <barrier>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>
namespace fextl { using std::shared_ptr; using std::vector; }
namespace LogMan::Msg { template<class... A> void EFmt(const char*, A...) {} }
struct Map { std::mutex M; std::unique_lock<std::mutex> AcquireWriteLock() { return std::unique_lock {M}; } };
static std::atomic<int> Made {0}, Live {0};
struct CodeBuffer { std::unique_ptr<Map> LookupCache = std::make_unique<Map>(); CodeBuffer() { Made++; Live++; } ~CodeBuffer() { Live--; }
  size_t TotalAllocationSize() const { return 0x1000000; } };
struct Manager { std::mutex M; std::shared_ptr<CodeBuffer> Latest;
  std::shared_ptr<CodeBuffer> GetLatest() { std::scoped_lock l {M}; return Latest; }
  std::shared_ptr<CodeBuffer> StartLargerCodeBuffer() { auto n = std::make_shared<CodeBuffer>(); std::scoped_lock l {M}; Latest = n; return n; } };
struct IosMigrateLockGuard { std::mutex& M; explicit IosMigrateLockGuard(std::mutex& m) : M(m) { M.lock(); } ~IosMigrateLockGuard() { M.unlock(); } };
struct Lookup { Map* Shared {}; void ChangeGuestToHostMapping(CodeBuffer&, Map& N, std::unique_lock<std::mutex>& l) { if (!l.owns_lock()) abort(); Shared = &N; } };
struct State { Lookup* LookupCache; };
struct CPUBackend {
  Manager& SharedCodeBuffers; std::shared_ptr<CodeBuffer> CurrentCodeBuffer; std::mutex IosMigrateLock; Lookup L; State S {&L}; State* ThreadState = &S; int Kept = 0;
  explicit CPUBackend(Manager& m) : SharedCodeBuffers(m), CurrentCodeBuffer(m.GetLatest()) { L.Shared = CurrentCodeBuffer->LookupCache.get(); }
  CodeBuffer* AcquireNewSharedCodeBuffer(const CodeBuffer* Full);
  void RegisterForSignalHandler(std::shared_ptr<CodeBuffer>) { Kept++; }
  void ClearCache();
};
#ifdef FEX_IOS_HOST
''' + part + clear + r'''
int main() {
  constexpr int N = 8; int Most = 0;
  for (int Round = 0; Round < 200; Round++) {
    Manager M; M.StartLargerCodeBuffer(); const int Before = Made;
    std::vector<std::unique_ptr<CPUBackend>> B; for (int i = 0; i < N; i++) B.push_back(std::make_unique<CPUBackend>(M));
    auto Full = M.GetLatest(); std::barrier Go {N}; std::vector<std::thread> T;
    for (int i = 0; i < N; i++) T.emplace_back([&, i] { Go.arrive_and_wait(); B[i]->ClearCache(); });
    for (auto& t : T) t.join();
    Most = std::max(Most, Made - Before);
    if (getenv("MADEIRA_FEX_CODEBUF_ONCE")) for (auto& b : B)
      if (b->CurrentCodeBuffer != M.Latest || b->L.Shared != M.Latest->LookupCache.get() || b->Kept != 1) { puts("not on the new buffer"); return 1; }
    // moved by the sweep while it waited: the full buffer is still named by the caller
    if (getenv("MADEIRA_FEX_CODEBUF_ONCE")) { const int Now = Made; CPUBackend X {M}; if (X.AcquireNewSharedCodeBuffer(Full.get()) != M.Latest.get() || Made != Now || X.Kept) { puts("swept thread"); return 1; }
      X.ClearCache(); if (Made != Now + 1) { puts("a really full latest buffer must be replaced"); return 1; } }
  }
  if (Live) { puts("leak"); return 1; }
  printf("%d\n", Most);
}
'''
with tempfile.TemporaryDirectory() as t:
    t = Path(t); (t / 'a.cpp').write_text(code)
    cxx = shutil.which('clang++') or 'c++'
    r = subprocess.run([cxx, '-std=c++20', '-O1', '-g', '-pthread', '-o', t / 'a', t / 'a.cpp'], capture_output=True, text=True)
    if r.returncode: print(r.stderr[:3000]); sys.exit(1)
    off = subprocess.run([t / 'a'], capture_output=True, text=True, env={}).stdout.strip()
    on = subprocess.run([t / 'a'], capture_output=True, text=True, env={'MADEIRA_FEX_CODEBUF_ONCE': '1'}).stdout.strip()
ok = on == '1' and off == '8'
print(('PASS' if ok else 'FAIL') + f': eight threads at once start {on} new buffer(s) with the switch, {off} without')
sys.exit(not ok)
