#!/usr/bin/env python3
"""dxmt-tasks-stop: DXMT's real task_scheduler (dxmt/src/dxmt/dxmt_tasks.hpp), stopped at the moment a worker has
found no work and is about to sleep. The stand-in condition variable only makes that moment longer (it still holds the
lock, as the real one does). Run from anywhere."""
import os, pathlib, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
root = dxmt_patched.root()
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


THREAD = r'''
#pragma once
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <thread>
#include <vector>
namespace dxmt {
using mutex = std::mutex;
struct thread : std::thread { using std::thread::thread; static unsigned hardware_concurrency() { return 2; } };
namespace this_thread { inline bool isInModuleDetachment() { return false; } }
inline std::atomic<int> about_to_sleep{0};
struct condition_variable {
  std::condition_variable c;
  void notify_one() { c.notify_one(); }
  void notify_all() { c.notify_all(); }
  template <typename P> void wait(std::unique_lock<std::mutex> &l, P pred) {
    while (!pred()) {
      about_to_sleep++;
      std::this_thread::sleep_for(std::chrono::milliseconds(200));   /* still locked, not yet asleep */
      c.wait(l);
    }
  }
};
}
'''
MAIN = r'''
#include "dxmt_tasks.hpp"
#include <cstdio>
#include <cstdlib>
#include <unistd.h>
namespace dxmt {
std::atomic<int> ran{0};
template <> struct task_trait<int *> {
  int *run_task(int *t) { ran++; return t; }
  bool get_done(int *) { return true; }
  void set_done(int *) {}
};
}
int main(int argc, char **argv) {
  int a = 0;
  std::thread([] { std::this_thread::sleep_for(std::chrono::seconds(5)); printf("HANG\n"); fflush(stdout); _exit(0); }).detach();
  {
    dxmt::task_scheduler<int *> s;
    if (argc > 1) { s.submit(&a); while (!dxmt::ran) usleep(100); }
    int n = dxmt::about_to_sleep;
    if (argc > 1) while (dxmt::about_to_sleep == n) usleep(100);
    else while (!dxmt::about_to_sleep) usleep(100);
  }
  printf("STOPPED\n");
}
'''
cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler')
    sys.exit(0)
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 'thread.hpp').write_text(THREAD)
    (d / 'util_win32_compat.h').write_text('#pragma once\n#define THREAD_PRIORITY_TIME_CRITICAL 15\ninline void *GetCurrentThread() { return nullptr; }\ninline int SetThreadPriority(void *, int) { return 1; }\n')
    (d / 'util_env.hpp').write_text('#pragma once\n#include <cstdlib>\n#include <string>\nnamespace dxmt::env { inline std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } }\n')
    (d / 'm.cpp').write_text(MAIN)
    r = subprocess.run([cxx, '-std=c++20', '-w', '-O1', f'-I{d}', f'-I{root / "dxmt/src/dxmt"}', str(d / 'm.cpp'), '-o', str(d / 'm'), '-pthread'], capture_output=True, text=True)
    if r.returncode:
        print('FAIL: does not compile\n' + r.stderr[-3000:])
        sys.exit(1)
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_TASKS_STOP_WAKEUP'}
    for args, what in (([], 'workers that never had work'), (['1'], 'a worker that just finished its last task')):
        out = subprocess.run([str(d / 'm'), *args], env=env, capture_output=True, text=True).stdout.strip()
        check(out == 'STOPPED', f'stop() returns: {what} ({out})')
    out = subprocess.run([str(d / 'm')], env={**env, 'MADEIRA_DXMT_TASKS_STOP_WAKEUP': '0'}, capture_output=True, text=True).stdout.strip()
    check(out == 'HANG', f'switch 0: the old order ({out})')
print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
