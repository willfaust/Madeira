#!/usr/bin/env python3
"""dxmt-mt-unlock-owner: the real d3d11_multithread.cpp. One thread is inside a context call when another turns
multithread protection on; afterwards the lock must still be free for everybody."""
import os, pathlib, re, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
root = dxmt_patched.root()
src = root / 'dxmt/src'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


def cut(text, start, opening='{', closing='}'):
    """The source from `start` to the brace that closes the first one after it."""
    begin = text.index(start)
    i = text.index(opening, begin)
    depth = 0
    while True:
        depth += (text[i] == opening) - (text[i] == closing)
        i += 1
        if not depth:
            return text[begin:i]


def run(code, env=None, files=(), flags=()):
    """Builds and runs `code`; gives (exit code or 'hang', output)."""
    cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
    if not cxx:
        print('SKIP: no C++ compiler')
        sys.exit(1 if failures else 0)
    with tempfile.TemporaryDirectory() as d:
        d = pathlib.Path(d)
        for name, body in files:
            (d / name).write_text(body)
        (d / 'm.cpp').write_text(code)
        r = subprocess.run([cxx, '-std=c++20', '-w', '-O1', *flags, f'-I{d}', str(d / 'm.cpp'), '-o', str(d / 'm'), '-pthread'],
                           capture_output=True, text=True)
        if r.returncode:
            print(r.stderr[-3000:])
            check(False, 'the cut-out source builds on the host')
            sys.exit(1)
        try:
            r = subprocess.run([str(d / 'm')], env={**os.environ, **(env or {})}, capture_output=True, text=True, timeout=20)
        except subprocess.TimeoutExpired:
            return 'hang', ''
        return r.returncode, r.stdout.strip()


ENV = '''
#include <cstdlib>
#include <string>
namespace dxmt::env { inline std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } }
'''

STUB = '''
#pragma once
#include <cstdint>
struct IUnknown { virtual int QueryInterface(int, void **) = 0; virtual unsigned AddRef() = 0; virtual unsigned Release() = 0; };
struct ID3D11Multithread : IUnknown { virtual void Enter() = 0; virtual void Leave() = 0; virtual int SetMultithreadProtected(int) = 0; virtual int GetMultithreadProtected() = 0; };
#define STDMETHODCALLTYPE
typedef int HRESULT; typedef unsigned ULONG; typedef int WINBOOL; typedef int REFIID;
'''
MAIN = '#include "real.cpp"\n' + '''
#include <thread>
#include <chrono>
#include <cstdio>
using namespace dxmt;
int main() {
  static d3d11_device_mutex m;
  m.lock();                                              // thread A: a context call begins, no protection yet
  std::thread([] { m.set_protected(true); }).join();     // thread B: SetMultithreadProtected(TRUE)
  m.unlock();                                            // thread A: the call ends
  m.lock(); m.unlock();                                  // thread A: the next call
  static std::atomic<bool> got{false};
  std::thread([] { m.lock(); got = true; m.unlock(); }).detach();
  for (int i = 0; i < 200 && !got; i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  printf(got ? "free" : "stuck"); fflush(stdout);
  if (!got) _Exit(0);
  static std::atomic<int> inside{0}, worst{0};           // and it still excludes
  auto w = [] { for (int i = 0; i < 20000; i++) { m.lock(); m.lock(); int n = ++inside; if (n > worst) worst = n; --inside; m.unlock(); m.unlock(); } };
  std::thread a(w), b(w); a.join(); b.join();
  printf(" %d", worst.load());
}
'''
files = [('real.cpp', (src / 'd3d11/d3d11_multithread.cpp').read_text(encoding='utf-8')),
         ('d3d11_multithread.hpp', (src / 'd3d11/d3d11_multithread.hpp').read_text(encoding='utf-8')),
         ('d3d11_4.h', STUB), ('util_bit.hpp', ''), ('util_env.hpp', '#pragma once' + ENV),
         ('util_likely.hpp', '#define likely(x) (x)\n#define unlikely(x) (x)\n'),
         ('thread.hpp', '#include <atomic>\n#include <cstdint>\nnamespace dxmt::this_thread { inline uint32_t get_id() { static std::atomic<uint32_t> n{0}; thread_local uint32_t id = ++n; return id; } }\n')]
r, out = run(MAIN, files=files)
check((r, out) == (0, 'free 1'), f'protection turned on in the middle of a call: the lock is free afterwards and excludes ({out})')
r, out = run(MAIN, {'MADEIRA_D3D11_MT_UNLOCK_OWNER': '0'}, files)
check(out == 'stuck', 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
