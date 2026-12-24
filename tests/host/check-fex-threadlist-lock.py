#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_FEX_THREADLIST_LOCK: FEX's thread list changes under the lock its walkers hold.

Runs IosThreadListScope, cut out of FEX/Source/Windows/ARM64EC/Module.cpp, in a model under
AddressSanitizer: one thread walks the list as the memory notifications do (code
invalidation lock only) while others start and end (thread creation lock). With the switch on no
freed entry is used; a thread that already holds the lock does not take it twice. Also checks that
both list changes use it and that build/fex-patches/0086 is what the tree holds.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'FEX/Source/Windows/ARM64EC/Module.cpp').read_text().replace('\r\n', '\n')
a = src.index('class IosThreadListScope {')
cls = src[a:src.index('\n};\n', a) + 4]
prog = r'''
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <shared_mutex>
#include <thread>
#include <unordered_map>
#include <vector>
static thread_local bool Mine;
struct CodeMutex { std::shared_mutex M; void lock() { if (Mine) abort(); M.lock(); Mine = true; } void unlock() { Mine = false; M.unlock(); } bool IosHeldExclusiveByThisThread() const { return Mine; } };
struct Ctx { CodeMutex M; CodeMutex& GetCodeInvalidationMutex() { return M; } } TheCtx, *CTX = &TheCtx;
namespace FEXCore::Utils::WritePriorityMutex { static bool IosEmissionLocksHeldBySelf() { return false; } }
static bool IosThreadListLock;
''' + cls + r'''
struct State { int Live = 1; char Pad[200]; };
static std::unordered_map<int, State*> Threads; static std::mutex TCM; static std::atomic<bool> Stop;
int main(int argc, char** argv) {
  IosThreadListLock = argv[1][0] == '1';
  { auto& M = CTX->GetCodeInvalidationMutex(); M.lock(); { IosThreadListScope Nested; } M.unlock(); }
  std::vector<std::thread> W;
  for (int t = 0; t < 3; t++) W.emplace_back([t] {
    for (int i = 0; i < 4000; i++) {
      const int Id = t * 100000 + i; auto* S = new State;
      { std::scoped_lock Lock(TCM); IosThreadListScope L; Threads.emplace(Id, S); }
      { std::scoped_lock Lock(TCM); auto it = Threads.find(Id); if (it != Threads.end()) { IosThreadListScope L; Threads.erase(it); } }
      delete S;
    }
  });
  std::thread Walk([] { long N = 0; while (!Stop) { auto& M = CTX->GetCodeInvalidationMutex(); M.lock(); for (auto T : Threads) N += T.second->Live; M.unlock(); } });
  for (auto& T : W) T.join();
  Stop = true; Walk.join();
  puts("ok");
}
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.cpp').write_text(prog.replace("std::unordered_map<int, State*> Threads", "std::unordered_map<int, State*> Threads(65536)"))
    b = subprocess.run([shutil.which('g++') or 'c++', '-std=c++20', '-w', '-O1', '-g', '-fsanitize=address', '-pthread', '-o', f'{t}/t', f'{t}/t.cpp'], capture_output=True, text=True)
    ok(b.returncode == 0, 'the model compiles' + ('' if not b.returncode else '\n' + b.stderr[-1500:]))
    r = subprocess.run([f'{t}/t', '1'], capture_output=True, text=True, timeout=100) if not b.returncode else None
    ok(r and r.returncode == 0, 'on: 12000 threads start and end under a running walk, no freed entry is used')
ok(src.count('IosThreadListScope ListLock;') == 2 and src.index('IosThreadListScope ListLock;') < src.index('Threads.emplace(ThreadTID, Thread);'), 'both list changes take it')
ok("getenv(\"MADEIRA_FEX_THREADLIST_LOCK\")" in src and "IosThreadListLock = E && E[0] == '1';" in src, 'off unless the switch is 1')
p = root / 'build/fex-patches/0086-fex-threadlist-lock.patch'
c = subprocess.run(['patch', '-p1', '-R', '--dry-run', '-f', '-d', str(root / 'FEX'), '-i', str(p)], capture_output=True, text=True)
ok(c.returncode == 0, 'the tree holds build/fex-patches/0086 exactly')
sys.exit(bool(bad))
