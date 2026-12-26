#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""[ec-exit-map] Runs the real ExitFunctionECJit and ExitFunctionECMap from FEX/Source/Windows/ARM64EC/Module.S.

The stretch of Module.S that holds the exits is assembled for Linux and run on an ARM64 CPU or under
qemu-aarch64, with a table of 240 images. Both exits must reach the same address with the same registers
for calls into images, returns into the pool, addresses no image covers, retired and reused entries and
four threads at once; and with calls that change DLL every time the new one must take
only a few table walks.
"""
import os, pathlib, re, shutil, subprocess, sys, tempfile

R = pathlib.Path(__file__).resolve().parents[2]
SRC = R / "FEX/Source/Windows/ARM64EC/Module.S"

C = r"""
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
typedef struct { uint64_t Pe, Jit, Size, Pad; } Entry;
Entry IosAliasEntries[1024];
volatile int IosAliasCount, IosAliasHot;
uint64_t IosAliasStats[4];
__attribute__((aligned(16))) uint64_t IosAliasJitSpan[2];
__attribute__((aligned(64))) Entry* volatile IosAliasMap[1024];
__attribute__((aligned(64))) uint64_t IosXpFex[4496];
uint64_t X64ReturnInstr = 0x1234;
/* run.S: calls Exit(x9 = Target) with x28 = Frame on a stack of its own; Out = x9 at the landing pad, sp move, lr, x4 */
void RunExit(void* Exit, uint64_t Target, void* Frame, uint64_t* Out, void* Stack);
extern char ExitFunctionECJit[], ExitFunctionECMap[], ExitFunctionECPlain[];
extern char Landing[];

static uint8_t* Pool; /* the "pool": every 16 bytes hold a word -4 and code that ends the run */
#define POOL (64u << 20)
static int Fail;
static void Check(int Ok, const char* What) { if (!Ok) { Fail++; printf("FAIL %s\n", What); } }
static uint64_t Rng(uint64_t* S) { *S ^= *S << 13; *S ^= *S >> 7; *S ^= *S << 17; return *S; }

typedef struct { uint8_t Frame[4096]; uint8_t Area[64]; uint64_t* Stack; } Thread;
static void ThreadInit(Thread* T) {
  memset(T, 0, sizeof *T);
  T->Stack = aligned_alloc(65536, 1 << 20);
  *(uint64_t*)(T->Frame + 3936) = (uint64_t)T->Area;
}
static void One(Thread* T, void* Exit, uint64_t Target, int Misaligned, uint64_t* Out) {
  uint64_t* Sp = T->Stack + (1 << 16) + (Misaligned ? 1 : 0) - 1; /* an x64 call leaves rsp at 8 mod 16 */
  Sp[0] = 0xabcd;
  T->Area[0] = 1;
  RunExit(Exit, Target, T->Frame, Out, Sp);
  Out[1] -= (uint64_t)Sp; Out[3] -= (uint64_t)Sp;
  Out[4] = T->Area[0];
}
static uint64_t Translate(uint64_t A) {
  for (int i = 0; i < IosAliasCount; i++) if (A - IosAliasEntries[i].Pe < IosAliasEntries[i].Size) return IosAliasEntries[i].Jit + (A - IosAliasEntries[i].Pe);
  return A;
}
static void Compare(Thread* A, Thread* B, uint64_t Target, int Mis, const char* What) {
  uint64_t X[8] = {0}, Y[8] = {0};
  One(A, ExitFunctionECJit, Target, Mis, X);
  One(B, ExitFunctionECMap, Target, Mis, Y);
  if (((uint32_t*)X[0])[-1] == 0xd63f0200) X[3] = Y[3] = 0; /* a return: x4 (x64 R10) holds nothing */
  if (X[0] != Translate(Target)) { Fail++; printf("FAIL %s target %llx reached %llx\n", What, (long long)Target, (long long)X[0]); }
  if (memcmp(X, Y, sizeof X)) { Fail++; printf("FAIL %s target %llx: old %llx/%llx/%llx/%llx/%llx new %llx/%llx/%llx/%llx/%llx\n", What, (long long)Target,
    (long long)X[0], (long long)X[1], (long long)X[2], (long long)X[3], (long long)X[4], (long long)Y[0], (long long)Y[1], (long long)Y[2], (long long)Y[3], (long long)Y[4]); }
}
static void* Worker(void* P) {
  Thread T; ThreadInit(&T);
  uint64_t S = 88172645463325252ull + (uint64_t)P * 7919, Bad = 0;
  for (int i = 0; i < 40000; i++) {
    Entry* E = &IosAliasEntries[Rng(&S) % IosAliasCount];
    uint64_t A = E->Pe + 16 + (Rng(&S) % (E->Size / 16 - 1)) * 16, O[8] = {0};
    One(&T, ExitFunctionECMap, A, i & 1, O);
    if (O[0] != E->Jit + (A - E->Pe)) Bad++;
  }
  return (void*)Bad;
}
int main(void) {
  Pool = mmap((void*)0x148000000, POOL, 7, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
  if (Pool == MAP_FAILED) return 2;
  /* 0: entry thunk offset 4+1 in the low bits is what the exits read before the target. Each 16-byte cell:
     [0] ldr x16 [1] br x16 is shared at the pool's start; [3] is the word before the next target. */
  uint32_t* W = (uint32_t*)Pool;
  uint64_t Land = (uint64_t)Landing;
  for (unsigned i = 0; i < POOL / 16; i++) {
    W[i * 4 + 0] = 0xd2800010 | ((Land & 0xffff) << 5);              /* movz x16, #lo */
    W[i * 4 + 1] = 0xf2a00010 | (((Land >> 16) & 0xffff) << 5);      /* movk x16, #hi, lsl 16 */
    W[i * 4 + 2] = 0xd61f0200;                                       /* br x16 */
    W[i * 4 + 3] = (i % 7 == 3) ? 0xd63f0200 : 0;                    /* blr x16 (a return), or thunk offset 0 */
  }
  __builtin___clear_cache((char*)Pool, (char*)Pool + POOL);
  /* 240 images from the top down, 64 KB aligned, like Wine's; the oldest is ntdll */
  uint64_t Pe = 0x71ffcf0000, Jit = (uint64_t)Pool, S = 1234567;
  for (int i = 0; i < 240; i++) {
    uint64_t Sz = (1 + Rng(&S) % 4) * 0x10000;
    Pe -= Sz + 0x10000 * (1 + (i % 3 ? 0 : Rng(&S) % 6000)); /* far enough apart that pages share map slots */
    IosAliasEntries[i] = (Entry){Pe, Jit, Sz, 0};
    Jit += Sz;
  }
  IosAliasCount = 240;
  IosAliasJitSpan[0] = (uint64_t)Pool; IosAliasJitSpan[1] = Jit - (uint64_t)Pool;
  Thread A, B; ThreadInit(&A); ThreadInit(&B);
  for (int i = 0; i < 200000; i++) {
    uint64_t R = Rng(&S); Entry* E = &IosAliasEntries[R % 240];
    uint64_t Off = 16 + (Rng(&S) % (E->Size / 16 - 1)) * 16;
    if (i % 5 == 4) Compare(&A, &B, E->Jit + Off, i & 8, "return into the pool");
    else Compare(&A, &B, E->Pe + Off, i & 8, "call into an image");
    if (i % 997 == 0) { /* an image goes away and another takes its slot and its address or not */
      Entry* D = &IosAliasEntries[Rng(&S) % 240]; Entry Old = *D;
      D->Size = 0;
      Compare(&A, &B, (uint64_t)Pool + 32, 0, "return after a retired entry");
      if (i & 1) D->Pe = Old.Pe + 0x4000000000ull * (1 + i % 3); /* a new address: the map still points here */
      D->Jit = Old.Jit; D->Size = Old.Size;
      if (Translate(D->Pe + 64) != Old.Jit + 64) Check(0, "harness");
      Compare(&A, &B, D->Pe + 64, 0, "call into a reused entry");
    }
  }
  Check(IosXpFex[0] == 0, "magic untouched");
  uint64_t Na = *(uint64_t*)(A.Frame + 3944), Nb = *(uint64_t*)(B.Frame + 3944), Sum = 0, Shards = 0;
  Check(Na == Nb, "both exits count the same calls");
  for (int i = 0; i < 16; i++) Shards += IosXpFex[8 + i * 8];
  Check(Shards == (Na & ~63ull) + (Nb & ~63ull), "x64->EC total");
  /* no image and not in the pool: the address is left alone (Linux can run the cell there) */
  uint8_t* Lone = mmap((void*)0x60000000, 65536, 7, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
  memcpy(Lone, Pool, 65536); __builtin___clear_cache((char*)Lone, (char*)Lone + 65536);
  uint64_t Miss = IosAliasStats[1];
  Compare(&A, &B, (uint64_t)Lone + 64, 0, "address no image covers");
  Check(IosAliasStats[1] == Miss + 1, "a miss is counted");
  /* span off (MADEIRA_EC_POOL_FASTOUT=0) */
  uint64_t Span = IosAliasJitSpan[1]; IosAliasJitSpan[1] = 0;
  Compare(&A, &B, (uint64_t)Pool + 160, 0, "return with the fast-out off");
  Compare(&A, &B, IosAliasEntries[3].Pe + 160, 0, "call with the fast-out off");
  IosAliasJitSpan[1] = Span;
  /* the pattern of a game: ntdll, kernelbase, ucrtbase and d3d11 in turn */
  memset((void*)IosAliasMap, 0, sizeof IosAliasMap); IosAliasStats[3] = 0;
  int Turn[4] = {1, 3, 7, 150}; uint64_t O[8];
  for (int i = 0; i < 100000; i++) One(&B, ExitFunctionECMap, IosAliasEntries[Turn[i & 3]].Pe + 64, 0, O);
  Check(IosAliasStats[3] <= 4, "calls that change DLL every time walk the table once per DLL");
  printf("walks for 100000 calls that change DLL every time: %llu\n", (long long)IosAliasStats[3]);
  pthread_t P[4]; void* Bad;
  for (long i = 0; i < 4; i++) pthread_create(&P[i], 0, Worker, (void*)i);
  for (int i = 0; i < 4; i++) { pthread_join(P[i], &Bad); Sum += (uint64_t)Bad; }
  if (Sum) printf("%llu wrong\n", (long long)Sum);
  Check(Sum == 0, "four threads at once");
  printf(Fail ? "%d FAILED\n" : "all equal\n", Fail);
  return Fail != 0;
}
"""

RUN = r"""
.global RunExit
RunExit:
  stp x29, x30, [sp, #-176]!
  stp x19, x20, [sp, #16]
  stp x21, x22, [sp, #32]
  stp x23, x24, [sp, #48]
  stp x25, x26, [sp, #64]
  stp x27, x28, [sp, #80]
  mov x19, sp      // callee-saved, not touched by the exits
  mov x20, x3
  mov x9, x1
  mov x28, x2
  mov x30, #0x55
  mov sp, x4
  br x0
.global Landing
Landing:
  mov x5, sp
  mov sp, x19
  stp x17, x5, [x20]
  stp x30, x4, [x20, #16]
  ldp x19, x20, [sp, #16]
  ldp x21, x22, [sp, #32]
  ldp x23, x24, [sp, #48]
  ldp x25, x26, [sp, #64]
  ldp x27, x28, [sp, #80]
  ldp x29, x30, [sp], #176
  ret
"""

def main():
    run = [] if os.uname().machine == "aarch64" else [shutil.which("qemu-aarch64") or shutil.which("qemu-aarch64-static")]
    cc = shutil.which("aarch64-linux-gnu-gcc") or (shutil.which("cc") if not run else None)
    if not cc or run == [None]:
        print("SKIP: needs aarch64-linux-gnu-gcc and qemu-aarch64 (or an ARM64 Linux machine)")
        return 0
    s = SRC.read_text()
    if "ExitFunctionECMap" not in s:
        print("FAIL: Module.S has no ExitFunctionECMap")
        return 1
    defs = "\n".join(re.findall(r"^#define IOS_FRAME_.*$", s, re.M))
    a = s.index(".global ExitFunctionECJit\n")
    b = s.index("  // Called into by FEXCore\n", a)
    first = s[a:b].rsplit("#endif", 1)[0]
    c = s.index("ios_ec_xlate_hit:\n", b)
    d = s.index(".global ExitFunctionSuspendPoint", c)
    tail = s[c:d].replace("#endif\n", "", 1)
    asm = (".arch armv8.2-a+lse\n" + defs + "\n.text\n.balign 16\n" + first +
           "\n.global ExitFunctionECPlain\nExitFunctionECPlain:\n" + tail + "\nExitFunctionSuspendPoint:\n  brk #1\n" + RUN)
    asm = asm.replace("mov w16, #0x200\n  movk w16, #0xd63f, lsl 16", "mov w16, #0x200\n  movk w16, #0xd63f, lsl #16")
    with tempfile.TemporaryDirectory() as t:
        t = pathlib.Path(t)
        (t / "exits.S").write_text(asm)
        (t / "main.c").write_text(C)
        exe = t / "exits"
        r = subprocess.run([cc, "-O1", "-g", "-static", "-no-pie", "-pthread", "-o", str(exe), str(t / "exits.S"), str(t / "main.c")],
                           capture_output=True, text=True)
        if r.returncode:
            print("FAIL: build\n" + r.stderr[-3000:])
            return 1
        r = subprocess.run([*run, str(exe)], capture_output=True, text=True, timeout=600)
        print(r.stdout[-3000:].rstrip())
        ok = r.returncode == 0
        if not ok:
            print("exit code", r.returncode, r.stderr[-500:])
    print("PASS check-fex-ec-exit-map" if ok else "FAIL check-fex-ec-exit-map")
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
