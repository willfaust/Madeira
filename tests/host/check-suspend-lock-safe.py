#!/usr/bin/env python3
"""suspend-lock-safe: a thread is paused only when it holds no FEX lock.

Compiles the REAL FEX lock (WritePriorityMutex.h, its Windows half) and the REAL wineserver code
(ios_suspend_probe in mach_ios.c) with small stand-ins for Mach and for the Win32 waits, then plays a
stop-the-world garbage collector against worker threads that take the lock.
  off: the collector must freeze (it waits for a lock whose holder it paused);
  on:  every round must finish, and no pause may be granted while a lock is held or queued for.
Also checks the half-second limit and that NtSuspendThread asks again on STATUS_RETRY.
Needs a C++20 compiler (g++ or clang++) on Linux x86-64 or arm64."""
import os, re, shutil, subprocess, sys, tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
def read(p): return open(os.path.join(ROOT, p), encoding="utf-8").read()
def die(m): print("FAIL:", m); sys.exit(1)

cxx = shutil.which("g++") or shutil.which("clang++")
if not cxx or not sys.platform.startswith("linux"):
    print("SKIP: needs g++ or clang++ on Linux"); sys.exit(0)

mach = read("build/wineserver/mach_ios.c")
start = mach.index("#define SUSPEND_WAIT_LIMIT")
end = mach.index("/* Apply ONE persistent Mach hold.", start)
probe = mach[start:end]

lock = read("FEX/FEXCore/include/FEXCore/Utils/WritePriorityMutex.h")
# the one thing the header takes from the CPU: the TEB register
lock, n = re.subn(r'__asm(?:__)? volatile\("mov %0, x18" : "=r"\((\w+)\)\);', r'\1 = SelfTeb;', lock)
if n < 2: die("the lock's TEB reads moved: %d found" % n)
lock = re.sub(r'#include <(FEXCore/[^>]+|synchapi\.h)>', '', lock)

for path, text in (("wine/server/thread.c", "ios_suspend_probe( thread )"),
                   ("build/ntdll-unix/thread_ios.c", "if (ret != STATUS_RETRY) break;")):
    if text not in read(path): die("%s: '%s' is gone" % (path, text))

SRC = r'''
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#include <mutex>
#include <shared_mutex>
#define ARCHITECTURE_arm64 1
#define _WIN32 1
static thread_local uint64_t SelfTeb;
#define ARRAY_SIZE(x) (sizeof(x)/sizeof((x)[0]))

// --- stand-ins for the emulator's side
struct Worker { alignas(16) char teb[0x2000]; pthread_t th; volatile int in_fex; volatile int paused_ack; volatile int want; volatile long loops; int paused; };
static thread_local Worker *Me;
namespace LogMan::Msg { template<class...A> void EFmt(A...) {} template<class...A> void IFmt(A...) {} }
#define LOGMAN_THROW_A_FMT(...) do {} while (0)
typedef int BOOL; typedef void *LPVOID; typedef uint32_t DWORD;
// a sleep in here is a system call: the thread is not in FEX's own code
extern "C" BOOL WaitOnAddress(volatile void *a, void *c, size_t s, DWORD ms) {
  if (Me) Me->in_fex = 0;
  for (int i = 0; i < 40 && !memcmp((void *)a, c, s); i++) usleep(50);
  if (Me) Me->in_fex = 1;
  return 1;
}
extern "C" void WakeByAddressSingle(void *) {}
extern "C" void WakeByAddressAll(void *) {}
namespace FEXCore::Utils::SpinWaitLock {
  static uint64_t GetCycleCounter() { timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_nsec + t.tv_sec * 1000000000ull; }
  static constexpr uint64_t CycleCounterFrequency = 1000000000;
  static uint32_t OneShotWFEBitComparison(uint32_t *f, uint32_t, uint32_t) { return std::atomic_ref<uint32_t>(*f).load(); }
}
#undef __linux__   // the Windows half of the header
@LOCK@
#define __linux__ 1

// --- stand-ins for Mach and the server
typedef int64_t timeout_t;
#define TICKS_PER_SEC 10000000
typedef uint32_t mach_port_t; typedef uint32_t mach_msg_type_number_t; typedef int mach_msg_type_name_t;
struct arm_thread_state64_t { uint64_t __pc; }; typedef arm_thread_state64_t *thread_state_t;
#define ARM_THREAD_STATE64_COUNT 1
#define ARM_THREAD_STATE64 6
#define MACH_MSG_TYPE_COPY_SEND 19
#define mach_task_self() 0
struct thread { unsigned id; int unix_pid; unsigned unix_tid; uint64_t teb; int ios_mach_suspended; };
static struct thread *current;
static Worker W[6]; static struct thread T[6];
static int real_on = 1; static int ios_real_suspend_enabled(void) { return real_on; }
static timeout_t skew;
static timeout_t monotonic_counter(void) { timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec*10000000ll + t.tv_nsec/100 + skew; }
static int mach_port_extract_right(int, unsigned n, int, mach_port_t *p, mach_msg_type_name_t *) { *p = n; return 0; }
static void mach_port_deallocate(int, mach_port_t) {}
static int halts[6];
static int thread_suspend(mach_port_t p) { if (halts[p]++) return 0; W[p].want = 1; pthread_kill(W[p].th, SIGUSR1); while (!W[p].paused_ack) sched_yield(); return 0; }
static int thread_resume(mach_port_t p) { if (--halts[p]) return 0; W[p].want = 0; while (W[p].paused_ack) sched_yield(); return 0; }
static int thread_get_state(mach_port_t p, int, thread_state_t s, mach_msg_type_number_t *) { s->__pc = W[p].in_fex; return 0; }
extern "C++" int ios_jit_pool_pc_is_fex(uintptr_t pc) { return pc == 1; }
static int ios_safe_read(uint64_t a, void *b, unsigned n) { memcpy(b, (void *)a, n); return 1; }
#define extern /* the probe declares its helper itself */
@PROBE@
#undef extern

static void on_usr1(int) { int e = errno; Me->paused_ack = 1; while (Me->want) { struct timespec t = {0, 20000}; nanosleep(&t, 0); } Me->paused_ack = 0; errno = e; }

static FEXCore::Utils::WritePriorityMutex::Mutex Code;
static volatile int stop; static int workers;
static void spin(int n) { for (volatile int i = 0; i < n; i++) {} }
static void hold_in_syscall() { Me->in_fex = 0; usleep(60); Me->in_fex = 1; }   // FEX calls the system with the lock held
static void *worker(void *a) {
  Me = (Worker *)a; SelfTeb = (uint64_t)Me->teb; int k = Me - W; unsigned r = k * 7919 + 1; Me->loops = 1;
  while (!stop) {
    r = r * 1103515245 + 12345; usleep((r >> 16) & 511);   /* the game's own code */
    Me->in_fex = 1;
    if (k % 3 == 2) { Code.lock(); if (r & 0x400000) hold_in_syscall(); spin(300); Code.unlock(); }
    else { Code.lock_shared(); if (r & 0x400000) hold_in_syscall(); spin(300); Code.unlock_shared(); }
    Me->in_fex = 0; Me->loops++;
  }
  return 0;
}
static volatile int gc_round; static volatile long bad, refused, gaveup; static int rounds;
static void *collector(void *) {
  static Worker C; Me = &C; SelfTeb = (uint64_t)C.teb;
  for (gc_round = 0; gc_round < rounds; gc_round++) {
    for (int i = 0; i < workers; i++) {
      int p; while ((p = ios_suspend_probe(&T[i])) > 0) { refused++; usleep(50); }
      thread_suspend(i); T[i].ios_mach_suspended = 1; if (p < 0) ios_suspend_probe_end(&T[i]);
      if (p < 0 && (*(uint32_t *)(W[i].teb + 0x16f0) || *(uint64_t *)(W[i].teb + 0x16b8))) bad++;
    }
    if (gc_round & 1) { Code.lock(); spin(100); Code.unlock(); } else { Code.lock_shared(); spin(100); Code.unlock_shared(); }
    for (int i = 0; i < workers; i++) { T[i].ios_mach_suspended = 0; thread_resume(i); }
    usleep(100);
  }
  return 0;
}
int main(int c, char **v) {
  int on = atoi(v[1]); rounds = atoi(v[2]); workers = 6; setenv("MADEIRA_SUSPEND_LOCK_SAFE", on ? "1" : "0", 1);
  struct sigaction sa = {}; sa.sa_handler = on_usr1; sigaction(SIGUSR1, &sa, 0);
  if (on == 2) {  // the limit: a holder that never lets go is paused after half a second, and a grant starts afresh
    unsigned s = 0; T[0] = { 0x24, 1, 0, (uint64_t)W[0].teb, 0 };
    pthread_t me; pthread_create(&W[0].th, 0, [](void *) -> void * { Me = &W[0]; Me->loops = 1; for (;;) usleep(10); }, 0); while (!W[0].loops) usleep(10);
    *(uint32_t *)(W[0].teb + 0x16f0) = 1;
    if (ios_suspend_probe(&T[0]) != 1) return 10;
    skew += TICKS_PER_SEC / 3; if (ios_suspend_probe(&T[0]) != 1) return 11;
    *(uint32_t *)(W[0].teb + 0x16f0) = 0; if (ios_suspend_probe(&T[0]) != -1) return 12; ios_suspend_probe_end(&T[0]);
    *(uint32_t *)(W[0].teb + 0x16f0) = 1; skew += TICKS_PER_SEC / 3; if (ios_suspend_probe(&T[0]) != 1) return 13;
    skew += TICKS_PER_SEC / 3; if (ios_suspend_probe(&T[0]) != 1) return 14;
    skew += TICKS_PER_SEC / 3; if (ios_suspend_probe(&T[0]) != 0) return 15;
    real_on = 0; if (ios_suspend_probe(&T[0]) != 0) return 16;
    puts("limit ok"); return 0;
  }
  for (int i = 0; i < workers; i++) { T[i] = { 0x20u + i * 4, 1, (unsigned)i, (uint64_t)W[i].teb, 0 }; pthread_create(&W[i].th, 0, worker, &W[i]); while (!W[i].loops) usleep(10); }
  pthread_t g; pthread_create(&g, 0, collector, 0);
  int last = -1, still = 0;
  while (gc_round < rounds && still < 30) { usleep(100000); if (gc_round == last) still++; else { still = 0; last = gc_round; } }
  long l = 0; for (int i = 0; i < workers; i++) { l += W[i].loops; }
  printf("%s rounds=%d of %d refused=%ld bad=%ld locks=%ld\n", gc_round < rounds ? "FROZEN" : "done", gc_round, rounds, refused, bad, l);
  fflush(stdout); _exit(gc_round < rounds ? 3 : bad ? 4 : 0);
}
'''
d = tempfile.mkdtemp()
try:
    open(d + "/t.cpp", "w").write(SRC.replace("@LOCK@", lock).replace("@PROBE@", probe))
    r = subprocess.run([cxx, "-std=c++20", "-O1", "-w", "-fpermissive", "-pthread", d + "/t.cpp", "-o", d + "/t"], capture_output=True, text=True)
    if r.returncode: die("does not compile:\n" + r.stderr[:3000])
    runs = [subprocess.Popen([d + "/t", a, n], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) for a, n in (("0", "4000"), ("1", "4000"), ("2", "0"))]
    res = [(p.communicate(timeout=120)[0].strip(), p.returncode) for p in runs]
finally:
    shutil.rmtree(d)
for name, (o, rc) in zip(("off  ", "on   ", "limit"), res): print(name, rc, o)
if res[0][1] != 3: die("without the switch the freeze must show")
if res[1][1] != 0: die("with the switch the collector must finish every round")
if res[2][1] != 0: die("the half-second limit")
print("PASS")
