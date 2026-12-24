// SPDX-License-Identifier: GPL-3.0-or-later
// Runs the real fast lock stubs (FEXCore Dispatcher/Arm64ECFastLocks.h) on an ARM64 CPU or under qemu-aarch64.
// Used by tests/host/check-fex-fast-locks.py.
#include "Interface/Core/Dispatcher/Arm64ECFastLocks.h"

#include <atomic>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <linux/futex.h>
#include <random>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <thread>
#include <ucontext.h>
#include <unistd.h>
#include <vector>

// What the emitter's labels need from FEXCore.
namespace FEXCore::Allocator {
void* aligned_alloc(size_t Align, size_t Size) { return ::aligned_alloc(Align, (Size + Align - 1) / Align * Align); }
void aligned_free(void* Ptr) { ::free(Ptr); }
}
namespace fextl {
[[noreturn]] void ReportAllocationFailure(size_t, size_t) { abort(); }
}

struct Section { // RTL_CRITICAL_SECTION
  uint64_t DebugInfo;
  int32_t LockCount, RecursionCount;
  uint64_t OwningThread;
  int32_t Wake;
  int32_t Pad;
  uint64_t SpinCount;
};
static_assert(offsetof(Section, LockCount) == 8 && offsetof(Section, RecursionCount) == 12 && offsetof(Section, OwningThread) == 16);

struct Frame { uint64_t Rip, ExitFunctionEC, Fast; };
struct Result { uint64_t Kind, Rax, Rcx, Target, GuestRsp, Sp; }; // Kind: 1 fast, 2 went to Wine's function

extern "C" void RunStub(uint64_t Stub, void* Crit, Frame* F, uint64_t* GuestStack, Result* R);
extern "C" char AfterFast[], AfterSlow[];
asm(R"(
.text
.global RunStub
RunStub:
  stp x29, x30, [sp, #-112]!
  stp x19, x20, [sp, #16]
  stp x21, x22, [sp, #32]
  stp x23, x24, [sp, #48]
  stp x25, x26, [sp, #64]
  stp x27, x28, [sp, #80]
  mov x20, sp
  mov x21, x4
  mov x16, x0
  mov x0, x1
  mov x28, x2
  mov x23, x3
  mov x8, #0x7777
  mov x9, #0x1234
  br x16
.global AfterFast
AfterFast:
  mov x16, #1
  b 1f
.global AfterSlow
AfterSlow:
  mov x16, #2
1:
  stp x16, x8, [x21]
  stp x0, x9, [x21, #16]
  mov x17, sp
  stp x23, x17, [x21, #32]
  mov sp, x20
  ldp x19, x20, [sp, #16]
  ldp x21, x22, [sp, #32]
  ldp x23, x24, [sp, #48]
  ldp x25, x26, [sp, #64]
  ldp x27, x28, [sp, #80]
  ldp x29, x30, [sp], #112
  ret
)");

static int Failures;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); ++Failures; } } while (0)

static FEXCore::Arm64ECFastLockAddresses Stubs;
static thread_local uint64_t* Teb;
static thread_local uint64_t TebStore[16];
static std::atomic<int> Faults;
static std::atomic<uint64_t> FastCount, SlowCount;
static Section* RaceSection;

static uint32_t Tid() { return static_cast<uint32_t>(TebStore[9]); }
static void InitThread(uint32_t Id) { Teb = TebStore; TebStore[9] = 0xABCD00000000ULL | Id; } // the high half must not get into OwningThread

// Wine's functions (dlls/ntdll/sync.c), with a futex as the semaphore.
static void Futex(int32_t* A, int Op, int32_t V) { syscall(SYS_futex, A, Op | FUTEX_PRIVATE_FLAG, V, nullptr, nullptr, 0); }
static void NativeEnter(Section* C) {
  if (__atomic_add_fetch(&C->LockCount, 1, __ATOMIC_SEQ_CST)) {
    if (C->OwningThread == Tid()) { C->RecursionCount++; return; }
    for (;;) {
      int32_t One = 1;
      if (__atomic_compare_exchange_n(&C->Wake, &One, 0, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) break;
      Futex(&C->Wake, FUTEX_WAIT, 0);
    }
  }
  C->OwningThread = Tid();
  C->RecursionCount = 1;
}
static void NativeLeave(Section* C) {
  if (--C->RecursionCount) {
    if (C->RecursionCount > 0) __atomic_sub_fetch(&C->LockCount, 1, __ATOMIC_SEQ_CST);
  } else {
    C->OwningThread = 0;
    if (__atomic_sub_fetch(&C->LockCount, 1, __ATOMIC_SEQ_CST) >= 0) {
      __atomic_store_n(&C->Wake, 1, __ATOMIC_SEQ_CST);
      Futex(&C->Wake, FUTEX_WAKE, 1);
    }
  }
}

static Result Call(uint64_t Stub, void* Crit) {
  Frame F {0, reinterpret_cast<uint64_t>(AfterSlow), reinterpret_cast<uint64_t>(AfterFast)};
  alignas(16) uint64_t Guest[4] {0x140001234, 1, 2, 3};
  Result R {};
  RunStub(Stub, Crit, &F, Guest, &R);
  CHECK(R.Rcx == reinterpret_cast<uint64_t>(Crit));
  if (R.Kind == 1) { // returned to the caller: address popped, RAX = 0, RIP stored, still on the emulator stack
    CHECK(R.Rax == 0 && R.Target == Guest[0] && F.Rip == Guest[0] && R.GuestRsp == reinterpret_cast<uint64_t>(&Guest[1]) && R.Sp != R.GuestRsp);
  } else { // Wine's function is entered exactly as before: nothing popped, target kept, on the guest stack
    CHECK(R.Rax == 0x7777 && R.Target == 0x1234 && F.Rip == 0 && R.GuestRsp == reinterpret_cast<uint64_t>(&Guest[0]) && R.Sp == R.GuestRsp);
  }
  return R;
}
static bool Enter(Section* C) { const bool Fast = Call(Stubs.EnterCS, C).Kind == 1; if (!Fast) NativeEnter(C); return Fast; }
static bool Leave(Section* C) { const bool Fast = Call(Stubs.LeaveCS, C).Kind == 1; if (!Fast) NativeLeave(C); return Fast; }

static void OnSignal(int Sig, siginfo_t*, void* Ctx) {
  auto& M = static_cast<ucontext_t*>(Ctx)->uc_mcontext;
  if (Sig == SIGTRAP) { // the forced race: a waiter arrives between the store and the release
    __atomic_add_fetch(&RaceSection->LockCount, 1, __ATOMIC_SEQ_CST);
    M.regs[10] = M.regs[0] + 8;
    M.pc += 4;
    return;
  }
  if (M.pc != Stubs.EnterCSFaultPC && M.pc != Stubs.LeaveCSFaultPC && M.pc != Stubs.LeaveCSStoreFaultPC) {
    const char Msg[] = "FAIL: fault at a place the frontend does not know\n";
    (void)!write(1, Msg, sizeof(Msg) - 1);
    _exit(1);
  }
  Faults++;
  M.pc = Stubs.Fallback; // what ARM64EC/Module.cpp does
}

int main(int argc, char** argv) {
  using namespace ARMEmitter;
  const int Loops = argc > 1 ? atoi(argv[1]) : 20000;
  const long HostPage = sysconf(_SC_PAGESIZE);
  auto* Code = static_cast<uint32_t*>(mmap(nullptr, 0x10000, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0));
  struct sigaction SA {};
  SA.sa_sigaction = OnSignal;
  SA.sa_flags = SA_SIGINFO;
  sigaction(SIGSEGV, &SA, nullptr);
  sigaction(SIGBUS, &SA, nullptr);
  sigaction(SIGTRAP, &SA, nullptr);
  InitThread(0x24);

  uint64_t Tp;
  asm volatile("mrs %0, tpidr_el0" : "=r"(Tp));
  Emitter Emit(reinterpret_cast<uint8_t*>(Code), 0x10000);
  BackwardLabel ReturnToGuest;
  (void)Emit.Bind(&ReturnToGuest);
  Emit.ldr(XReg::x11, XReg::x28, offsetof(Frame, Fast));
  Emit.br(XReg::x11);
  Stubs = FEXCore::CPU::EmitArm64ECFastLocks(Emit,
                                             {.TebTsdOffset = static_cast<uint32_t>(reinterpret_cast<uint64_t>(&Teb) - (Tp & ~7ULL)),
                                              .StateRIP = offsetof(Frame, Rip),
                                              .ExitFunctionEC = offsetof(Frame, ExitFunctionEC)},
                                             &ReturnToGuest);
  const auto* End = Emit.GetCursorAddress<uint32_t*>();
  int TebReads = 0;
  uint32_t* RaceInsn = nullptr;
  for (auto* I = Code; I != End; ++I) {
    if ((*I & ~0x1FU) == 0xD53BD060) { *I = 0xD53BD040 | (*I & 0x1F); ++TebReads; } // TPIDRRO_EL0 is 0 on Linux: use TPIDR_EL0
    if (reinterpret_cast<uint64_t>(I) > Stubs.LeaveCSStoreFaultPC && *I == 0x9100200A) RaceInsn = I; // add x10, x0, #8
  }
  __builtin___clear_cache(reinterpret_cast<char*>(Code), reinterpret_cast<char*>(Code) + 0x10000);
  CHECK(TebReads == 1);
  CHECK(RaceInsn);
  printf("stubs: %ld instructions\n", static_cast<long>(End - Code) - 2);

  // One thread, each case by hand.
  Section C {0x11, -1, 0, 0, 0, 0, 0x2000};
  CHECK(Enter(&C) && C.LockCount == 0 && C.RecursionCount == 1 && C.OwningThread == 0x24 && C.DebugInfo == 0x11 && C.SpinCount == 0x2000);
  CHECK(!Enter(&C) && C.LockCount == 1 && C.RecursionCount == 2);  // recursive: Wine's function
  CHECK(!Leave(&C) && C.LockCount == 0 && C.RecursionCount == 1 && C.OwningThread == 0x24);
  CHECK(Leave(&C) && C.LockCount == -1 && C.RecursionCount == 0 && C.OwningThread == 0);
  C = {0, 1, 1, 0x24, 0, 0, 0}; // held by us, one waiter
  CHECK(!Leave(&C) && C.LockCount == 0 && C.Wake == 1);
  C = {0, 0, 1, 0x99, 0, 0, 0}; // held by somebody else: Wine's function, section untouched
  CHECK(Call(Stubs.EnterCS, &C).Kind == 2 && C.LockCount == 0 && C.RecursionCount == 1 && C.OwningThread == 0x99);

  // Every random state: the stub (plus Wine's function when it declines) must leave what Wine's function alone leaves.
  std::mt19937 Rng(1);
  for (int i = 0; i < 20000; ++i) {
    Section A {Rng(), static_cast<int32_t>(Rng() % 5) - 1, static_cast<int32_t>(Rng() % 4), (Rng() & 1) ? 0x24ULL : (Rng() & 1) ? 0x99ULL : 0ULL, 1, 0, Rng()};
    Section B = A;
    if (Rng() & 1) { Enter(&A); NativeEnter(&B); } else { Leave(&A); NativeLeave(&B); }
    if (memcmp(&A, &B, sizeof(A))) { CHECK(!"stub and Wine's function differ"); break; }
  }

  // Bad pointers. The section must not be changed before the fault, and nothing may fault anywhere else.
  auto* Mem = static_cast<uint8_t*>(mmap(nullptr, 3 * HostPage, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0));
  for (int Off = 0; Off < 4096; ++Off) { // unaligned, or across a page: declined without touching it
    auto* S = Mem + HostPage - 4096 + Off;
    const int32_t Free = -1;
    memcpy(S + 8, &Free, 4);
    const bool Declined = Call(Stubs.EnterCS, S).Kind == 2;
    CHECK(Declined == ((Off & 7) != 0 || Off + 0x18 > 4096));
    memset(Mem, 0, 2 * HostPage);
  }
  Section* S = reinterpret_cast<Section*>(Mem + 2 * HostPage);
  *S = {0, 0, 1, 0x24, 0, 0, 0};
  mprotect(S, HostPage, PROT_READ);
  Faults = 0;
  CHECK(Call(Stubs.LeaveCS, S).Kind == 2 && Faults == 1 && S->RecursionCount == 1 && S->LockCount == 0 && S->OwningThread == 0x24);
  mprotect(S, HostPage, PROT_READ | PROT_WRITE);
  S->LockCount = -1;
  mprotect(S, HostPage, PROT_READ);
  CHECK(Call(Stubs.EnterCS, S).Kind == 2 && Faults == 2 && S->LockCount == -1);
  mprotect(S, HostPage, PROT_NONE);
  CHECK(Call(Stubs.EnterCS, S).Kind == 2 && Call(Stubs.LeaveCS, S).Kind == 2 && Faults == 4);
  CHECK(Call(Stubs.EnterCS, nullptr).Kind == 2 && Faults == 5);

  // A waiter arriving inside Leave, forced.
  const uint32_t Saved = *RaceInsn;
  *RaceInsn = 0xD4200000; // brk #0
  __builtin___clear_cache(reinterpret_cast<char*>(RaceInsn), reinterpret_cast<char*>(RaceInsn + 1));
  C = {0, 0, 1, 0x24, 0, 0, 0};
  RaceSection = &C;
  CHECK(Call(Stubs.LeaveCS, &C).Kind == 2 && C.LockCount == 1 && C.RecursionCount == 1 && C.OwningThread == 0x24);
  *RaceInsn = Saved;
  __builtin___clear_cache(reinterpret_cast<char*>(RaceInsn), reinterpret_cast<char*>(RaceInsn + 1));

  // Threads: a lost update means two owners, a hang means a lost wake-up (the caller has a time limit).
  Section Shared[2] {{0, -1, 0, 0, 0, 0, 0}, {0, -1, 0, 0, 0, 0, 0}};
  volatile uint64_t Counter[2] {};
  std::vector<std::thread> Threads;
  constexpr int NThreads = 4;
  for (int T = 0; T < NThreads; ++T) {
    Threads.emplace_back([&, T] {
      InitThread(0x100 + T * 4);
      std::mt19937 R(T);
      uint64_t Fast = 0, Slow = 0;
      for (int i = 0; i < Loops; ++i) {
        const int K = (R() & 7) == 0;
        Section* X = &Shared[K];
        const uint32_t Mix = R(); // stub and Wine's function used against each other on one section
        if (Mix & 1) { Enter(X) ? ++Fast : ++Slow; } else NativeEnter(X);
        CHECK(X->OwningThread == Tid() && X->RecursionCount == 1);
        Counter[K] = Counter[K] + 1;
        if ((Mix & 0xF0) == 0) { Enter(X); Leave(X); }
        if (Mix & 2) { Leave(X) ? ++Fast : ++Slow; } else NativeLeave(X);
      }
      FastCount += Fast;
      SlowCount += Slow;
    });
  }
  for (auto& T : Threads) T.join();
  CHECK(Counter[0] + Counter[1] == static_cast<uint64_t>(NThreads) * Loops);
  for (auto& X : Shared) CHECK(X.LockCount == -1 && X.RecursionCount == 0 && X.OwningThread == 0);
  CHECK(FastCount > 0 && SlowCount > 0);
  printf("threads: %d x %d, fast %lu, Wine's function %lu\n", NThreads, Loops, FastCount.load(), SlowCount.load());
  printf(Failures ? "FAILED: %d\n" : "ALL OK\n", Failures);
  return Failures != 0;
}
