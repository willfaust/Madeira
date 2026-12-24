#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""fex-compile-guard: runs the real IosCompileScope + IosRemoteMigrateStale text with stand-in types.
Usage: check-fex-compile-guard.py [FEX checkout with the patch applied]"""
import os,re,subprocess,sys,tempfile
here=os.path.dirname(os.path.abspath(__file__))
fex=sys.argv[1] if len(sys.argv)>1 else os.path.join(here,'..','..','FEX')
s=open(os.path.join(fex,'FEXCore/Source/Interface/Core/CPUBackend.cpp')).read()
if 'fex-compile-guard' not in s:
    print('SKIP: the FEX tree does not have fex-compile-guard applied (build/fex-patches/apply.sh)'); sys.exit(0)
a=s.index('  // madeira [fex-compile-guard]: see CPUBackend.h'); b=s.index('  /* madeira [dead-thread-codebuf]',a)
body=s[a:b]
h=open(os.path.join(fex,'FEXCore/Source/Interface/Core/CPUBackend.h')).read()
m=re.search(r'    class IosCompileScope \{.*?\n    \};\n    std::atomic<uint32_t> IosCompileDepth \{0\};\n',h,re.S)
core=open(os.path.join(fex,'FEXCore/Source/Interface/Core/Core.cpp')).read()
for fn in('CompileBlock','CompileSingleStep'):
    i=core.index('uintptr_t ContextImpl::%s('%fn); seg=core[i:core.index('GuardSignalDeferringSection',i)]
    assert 'IosCompileScope CompileScope {*Thread->CPUBackend};' in seg, fn+' does not open the scope before its first lock'
src='''#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <memory>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>
namespace fextl { template<class T> using shared_ptr = std::shared_ptr<T>; template<class T> using vector = std::vector<T>; }
static std::function<void()> OnMapLock;   // runs between the two migrate-lock sections
struct Map { std::mutex M; std::unique_lock<std::mutex> AcquireWriteLock() { std::unique_lock<std::mutex> l{M}; if (OnMapLock) OnMapLock(); return l; } };
struct CodeBuffer { std::shared_ptr<Map> LookupCache = std::make_shared<Map>(); std::atomic<bool> Alive {true}; };
struct Frame { int SignalHandlerRefCounter = 0; };
struct TLookup { int Moves = 0; void ChangeGuestToHostMapping(CodeBuffer&, Map&, std::unique_lock<std::mutex>&) { ++Moves; } };
struct TState { Frame F; Frame* CurrentFrame = &F; TLookup L; TLookup* LookupCache = &L; };
namespace FEXCore::Core { static void ResetCallRetStack(TState*, const char*) {} }
struct IosMigrateLockGuard { std::atomic<uint64_t>& L; explicit IosMigrateLockGuard(std::atomic<uint64_t>& L) : L(L) { uint64_t E = 0; while (!L.compare_exchange_weak(E, 1, std::memory_order_acquire)) { E = 0; std::this_thread::yield(); } } ~IosMigrateLockGuard() { L.store(0, std::memory_order_release); } };
class CPUBackend { public:
    mutable std::atomic<uint64_t> IosMigrateLock {0};
'''+m.group(0)+'''    int IosRemoteMigrateStale(const fextl::shared_ptr<CodeBuffer>& LatestBuf);
    TState S; TState* ThreadState = &S; fextl::shared_ptr<CodeBuffer> CurrentCodeBuffer = std::make_shared<CodeBuffer>();
    fextl::vector<fextl::shared_ptr<CodeBuffer>> SignalHandlerCodeBuffers;
};
'''+body+'''
static int bad; static void want(const char* n, long g, long w) { printf("%s %s: %ld (want %ld)\\n", g == w ? "PASS" : "FAIL", n, g, w); bad += g != w; }
int main() {
  const char* E = getenv("MADEIRA_FEX_COMPILE_GUARD"); const bool On = E && E[0] == '1';
  auto New = std::make_shared<CodeBuffer>();
  { CPUBackend B; want("parked thread is moved", B.IosRemoteMigrateStale(New), 1); want("nothing left to move", B.IosRemoteMigrateStale(New), 0); }
  { CPUBackend B; auto Old = B.CurrentCodeBuffer; { CPUBackend::IosCompileScope C {B}; want("compile before the sweep", B.IosRemoteMigrateStale(New), On ? -2 : 1); want("  generation kept", B.CurrentCodeBuffer == Old, On); }
    want("after the compile", B.IosRemoteMigrateStale(New), On ? 1 : 0); want("  depth back to 0", B.IosCompileDepth.load(), 0); }
  { CPUBackend B; std::unique_ptr<CPUBackend::IosCompileScope> C; OnMapLock = [&] { if (!C) C.reset(new CPUBackend::IosCompileScope {B}); };
    want("compile starts between the locks", B.IosRemoteMigrateStale(New), On ? -2 : 1); OnMapLock = nullptr; C.reset(); want("  retried later", B.IosRemoteMigrateStale(New), On ? 1 : 0); }
  { CPUBackend B; { CPUBackend::IosCompileScope A {B}; { CPUBackend::IosCompileScope C {B}; } want("nested: outer still held", B.IosRemoteMigrateStale(New), On ? -2 : 1); } want("nested: released", B.IosCompileDepth.load(), 0); }
  // two threads: count how often the generation changes under a compile
  { CPUBackend B; std::atomic<bool> Stop {false}; std::atomic<long> Moved {0}; long Under = 0;
    std::thread T([&] { while (!Stop) { auto N = std::make_shared<CodeBuffer>(); Moved += B.IosRemoteMigrateStale(N) == 1; } });
    for (int i = 0; i < 60000 || !Moved; i++) { { CPUBackend::IosCompileScope C {B}; CodeBuffer *P, *Q; { IosMigrateLockGuard g {B.IosMigrateLock}; P = B.CurrentCodeBuffer.get(); } for (int k = 0; k < 40; k++) { std::atomic_signal_fence(std::memory_order_seq_cst); } { IosMigrateLockGuard g {B.IosMigrateLock}; Q = B.CurrentCodeBuffer.get(); } Under += P != Q; } if (!(i & 7)) std::this_thread::yield(); if (i > 5000000) break; }
    Stop = true; T.join(); printf("swaps under a running compile: %ld of %ld\\n", Under, Moved.load()); want("swaps seen at all", Moved > 0, 1); if (On) want("none under a compile", Under, 0); else want("race shows with the switch off", Under > 0, 1); }
  return bad != 0; }
'''
with tempfile.TemporaryDirectory() as d:
    open(d+'/t.cpp','w').write(src); rc=0
    for san in('address,undefined','thread'):
        subprocess.run(['clang++' if subprocess.run(['which','clang++'],capture_output=True).returncode==0 else 'g++','-std=c++20','-O1','-g','-fsanitize='+san,d+'/t.cpp','-o',d+'/t','-pthread'],check=True)
        for on in('0','1'):
            print('--',san,'switch',on); sys.stdout.flush()
            rc|=subprocess.run([d+'/t'],env=dict(os.environ,MADEIRA_FEX_COMPILE_GUARD=on),timeout=60).returncode
sys.exit(1 if rc else 0)
