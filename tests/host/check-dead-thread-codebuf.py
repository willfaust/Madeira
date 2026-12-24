#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""[dead-thread-codebuf] A thread ended by another thread gives its FEX code buffer back once it has really ended.

Slay the Spire 2 (0.2.229, iPad16,8): each of two threads the game terminated kept a 128 MB code buffer for the
rest of the run, until "EXEC ALLOC FAILED even at 0x100000 - JIT pool exhausted" froze the game. The code between
the markers below is taken out of CPUBackend.cpp, compiled with small stand-ins for FEX's classes and run.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
cpu = (root / 'FEX/FEXCore/Source/Interface/Core/CPUBackend.cpp').read_text()
mod = (root / 'FEX/Source/Windows/ARM64EC/Module.cpp').read_text()
thr = (root / 'build/ntdll-unix/thread_ios.c').read_text()
vir = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
if 'IosSweepEndedThreads' not in cpu:
    print('SKIP: build/fex-patches/apply.sh has not been run on FEX yet (0076-dead-thread-codebuf.patch)')
    sys.exit(0)
ok = True


def check(what, cond):
    global ok
    print(('ok   ' if cond else 'FAIL ') + what)
    ok = ok and bool(cond)


def function(text, signature, end='\n  }\n'):
    start = text.index(signature)
    return text[start:text.index(end, start) + len(end)]


keep = mod[mod.index('if (!Self && IosEcTermKeep())'):]
keep = keep[:keep.index('return STATUS_SUCCESS;')]
check('only behind the switch, after the live sweep slot is gone',
      keep.index('IosSweepUnregisterThread(') < keep.index('if (IosDeadThreadFree())') < keep.index('IosSweepKeepEndedThread('))
check('off unless MADEIRA_FEX_DEAD_THREAD_FREE = 1', "const bool V = E && E[0] == '1' && E[1] == '\\0';" in mod)
check('module and ntdll use the same private class', '(0x4d45)' in mod and '(int)class == 0x4d45' in thr)
check('the answer is the pthread_exit_wrapper bit, release/acquire',
      'ios_thread_died( (unsigned)' in thr and '__ATOMIC_RELEASE );   /* ml-erE179; release: ios_thread_has_ended */' in vir
      and '__ATOMIC_ACQUIRE' in function(vir, 'int ios_thread_has_ended( unsigned tid )', '\n}\n'))
sweep = cpu[cpu.index('extern "C" void IosMaybeSweepCodeBuffers('):]
check('ended threads are handled before the gate closes', sweep.index('IosSweepEndedThreads(Latest)') < sweep.index('IosCodeBufferSweepGate, 1'))
release = function(cpu, '  size_t CPUBackend::IosReleaseEndedThread(')
check('nothing that may be reclaimed with the thread is touched',
      not any(w in release for w in ('CurrentFrame', 'ResetCallRetStack', 'ClearThreadLocalCaches')))

table = cpu[cpu.index('    struct IosEndedSlot {'):cpu.index('  static std::atomic<uint32_t> IosSweepRetryLeft {0};')]
table = '  namespace {\n' + table
program = r'''
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <mutex>
#include <set>
#include <utility>
#include <vector>
namespace fextl { using std::shared_ptr; using std::vector; }
struct LogMan { struct Msg { template<class... A> static void EFmt(const char*, A...) {} }; };
struct Map {};
static size_t LiveBytes;
struct CodeBuffer {
  size_t Size; std::unique_ptr<Map> LookupCache {new Map};
  explicit CodeBuffer(size_t S) : Size(S) { LiveBytes += S; }
  ~CodeBuffer() { LiveBytes -= Size; }
  size_t TotalAllocationSize() const { return Size; }
};
struct Lookup { Map* Shared; };
struct CPUBackend;
namespace FEXCore::Core { struct InternalThreadState { std::unique_ptr<::CPUBackend> CPUBackend; Lookup* LookupCache; }; }
struct IosMigrateLockGuard { static uint64_t Me() { return 1; } };
struct CPUBackend {
  std::atomic<uint64_t> IosMigrateLock {0};
  FEXCore::Core::InternalThreadState* ThreadState;
  fextl::shared_ptr<CodeBuffer> CurrentCodeBuffer;
  fextl::vector<fextl::shared_ptr<CodeBuffer>> SignalHandlerCodeBuffers;
  size_t IosReleaseEndedThread(const fextl::shared_ptr<CodeBuffer>&);
};
@RELEASE@
static std::mutex& IosSweepRegistryLock() { static std::mutex M; return M; }
@TABLE@
static std::set<uint32_t> Dead;
static bool Ended(uint32_t T) { return Dead.count(T) != 0; }
#define CHECK(c) do { if (!(c)) { printf("FAIL %s\n", #c); return 1; } } while (0)
int main() {
  const size_t MB = 1 << 20;
  auto Make = [](fextl::shared_ptr<CodeBuffer> B) {
    auto* T = new FEXCore::Core::InternalThreadState {std::make_unique<CPUBackend>(), new Lookup {B->LookupCache.get()}};
    T->CPUBackend->ThreadState = T; T->CPUBackend->CurrentCodeBuffer = B; return T;
  };
  auto Latest = std::make_shared<CodeBuffer>(128 * MB);
  CHECK(IosSweepEndedThreads(Latest) == 0);                   // switch off: empty table, nothing called
  auto* A = Make(Latest);
  IosSweepKeepEndedThread(A, 0x1ec, Ended); IosSweepKeepEndedThread(A, 0x1ec, Ended);
  Latest = std::make_shared<CodeBuffer>(128 * MB);
  CHECK(IosSweepEndedThreads(Latest) == 1 && LiveBytes == 256 * MB);   // terminated but still running: untouched
  CHECK(A->LookupCache->Shared != Latest->LookupCache.get());
  Dead.insert(0x1ec);
  CHECK(IosSweepEndedThreads(Latest) == 0 && LiveBytes == 128 * MB);   // ended: the old 128 MB is back
  CHECK(A->LookupCache->Shared == Latest->LookupCache.get());
  auto* B = Make(Latest); IosSweepKeepEndedThread(B, 0x204, Ended); Dead.insert(0x204);
  for (int i = 0; i < 40; i++) {                               // every later generation
    Latest = std::make_shared<CodeBuffer>(128 * MB);
    CHECK(IosSweepEndedThreads(Latest) == 0 && LiveBytes == 128 * MB);
  }
  auto* C = Make(Latest); C->CPUBackend->IosMigrateLock = 99; IosSweepKeepEndedThread(C, 7, Ended); Dead.insert(7);
  Latest = std::make_shared<CodeBuffer>(16 * MB);
  CHECK(IosSweepEndedThreads(Latest) == 0 && LiveBytes == 144 * MB);   // ended holding its lock: no wait, still pinned
  for (uint32_t t = 1000; t < 1100; t++) IosSweepKeepEndedThread(Make(Latest), t, Ended);   // more than the table holds
  CHECK(IosSweepEndedThreads(Latest) == 61);
  puts("ok   the code out of CPUBackend.cpp, run"); return 0;
}
'''.replace('@RELEASE@', release).replace('@TABLE@', table)
cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if cxx:
    with tempfile.TemporaryDirectory() as d:
        src, exe = Path(d) / 't.cpp', Path(d) / 't'
        src.write_text(program)
        r = subprocess.run([cxx, '-std=c++20', '-Wall', '-o', str(exe), str(src), '-pthread'], capture_output=True, text=True)
        check('it compiles', r.returncode == 0)
        if r.returncode:
            print(r.stderr[:3000])
        else:
            r = subprocess.run([str(exe)], capture_output=True, text=True, timeout=30)
            print(r.stdout, end='')
            check('it runs clean', r.returncode == 0)
else:
    print('skip the run: no C++ compiler')
sys.exit(0 if ok else 1)
