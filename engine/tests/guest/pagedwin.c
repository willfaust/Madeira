// Paged guest memory through Wine (docs/WEB_ENGINE.md): big allocations
// should land above 4 GB (Wine's map_paged_view asks the kernel), and work
// like any memory there: every size of access, memcpy/memset, file I/O into
// and out of it, atomics, critical sections, SRW locks and condition
// variables, WaitOnAddress, decommit/recommit, VirtualProtect, VirtualQuery,
// and more of it than the pager's frame pool holds. Prints one line per check,
// then PASS or FAIL.
//   pagedwin [MB]   (default 256)
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
#define CHECK(cond, ...) do { if (!(cond)) { fails++; printf("  FAIL: " __VA_ARGS__); printf("\n"); fflush(stdout); } } while (0)

static uint64_t mix(uint64_t x) {
  x ^= x >> 33; x *= 0xff51afd7ed558ccdull; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ull; x ^= x >> 33;
  return x;
}

struct shared {
  volatile LONG64 counter;
  CRITICAL_SECTION cs;
  uint64_t cs_count;
  SRWLOCK srw;
  CONDITION_VARIABLE cv;
  int turn;
  volatile LONG wake_word;
  int handoffs;
};
static struct shared *sh;

#define THREADS 4
#define ITERS 20000

static DWORD WINAPI worker(void *arg) {
  int id = (int)(intptr_t)arg;
  for (int i = 0; i < ITERS; i++) {
    InterlockedIncrement64(&sh->counter);
    EnterCriticalSection(&sh->cs);
    sh->cs_count++;
    LeaveCriticalSection(&sh->cs);
  }
  // take turns through a condition variable
  for (int r = 0; r < 50; r++) {
    AcquireSRWLockExclusive(&sh->srw);
    while (sh->turn % THREADS != id) SleepConditionVariableSRW(&sh->cv, &sh->srw, INFINITE, 0);
    sh->turn++;
    sh->handoffs++;
    WakeAllConditionVariable(&sh->cv);
    ReleaseSRWLockExclusive(&sh->srw);
  }
  return 0;
}

static DWORD WINAPI waker(void *arg) {
  (void)arg;
  Sleep(50);
  InterlockedExchange(&sh->wake_word, 1);
  WakeByAddressAll((void *)&sh->wake_word);
  return 0;
}

int main(int argc, char **argv) {
  const size_t mb = argc > 1 ? strtoul(argv[1], NULL, 10) : 256, len = mb << 20;
  printf("pid %lu: ucrtbase at %p, memset at %p (via %p)\n", GetCurrentProcessId(), (void *)GetModuleHandleA("ucrtbase.dll"),
         (void *)GetProcAddress(GetModuleHandleA("ucrtbase.dll"), "memset"), (void *)(void (*)(void))memset);
  uint8_t *p = VirtualAlloc(NULL, len, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
  if (!p) { printf("VirtualAlloc failed: %lu\n", GetLastError()); return 1; }
  printf("VirtualAlloc %zu MB at %p (%s 4 GB)\n", mb, (void *)p, (uintptr_t)p >> 32 ? "above" : "below");
  fflush(stdout);

  int zero = 1;
  for (size_t i = 0; i < len; i += 4093) if (p[i]) { zero = 0; break; }
  CHECK(zero, "fresh memory isn't zero");
  printf("zero: ok\n");

  for (size_t base = 0x10000 - 20; base < 0x10000 + 20; base++) {
    *(uint8_t *)(p + base) = 0x5a;
    CHECK(*(volatile uint8_t *)(p + base) == 0x5a, "u8 at %zx", base);
    *(uint32_t *)(p + base) = 0x89abcdefu;
    CHECK(*(volatile uint32_t *)(p + base) == 0x89abcdefu, "u32 at %zx", base);
    *(uint64_t *)(p + base) = 0x0123456789abcdefull;
    CHECK(*(volatile uint64_t *)(p + base) == 0x0123456789abcdefull, "u64 at %zx", base);
  }
  printf("sizes and crossings: ok\n");

  for (size_t i = 0; i < len / 8; i += 509) ((uint64_t *)p)[i] = mix(i);
  int pat = 1;
  for (size_t i = 0; i < len / 8; i += 509) if (((uint64_t *)p)[i] != mix(i)) { pat = 0; CHECK(0, "pattern at %zx", i * 8); break; }
  if (pat) printf("pattern over %zu MB: ok\n", mb);

  memset(p + 0x30000 - 100, 0xab, 300000);
  int ms = 1;
  for (size_t i = 0; i < 300000; i++) if (p[0x30000 - 100 + i] != 0xab) { ms = 0; break; }
  CHECK(ms, "memset");
  for (size_t i = 0; i < 200000; i++) p[0x80000 + i] = (uint8_t)(i * 7);
  memcpy(p + 0xc0000 - 3, p + 0x80000, 200000);
  int mc = 1;
  for (size_t i = 0; i < 200000; i++) if (p[0xc0000 - 3 + i] != (uint8_t)(i * 7)) { mc = 0; break; }
  CHECK(mc, "memcpy");
  memmove(p + 0x80000 + 1000, p + 0x80000, 150000);
  int mm = 1;
  for (size_t i = 0; i < 150000; i++) if (p[0x80000 + 1000 + i] != (uint8_t)(i * 7)) { mm = 0; break; }
  CHECK(mm, "memmove");
  printf("memset/memcpy/memmove: ok\n");

  // WriteFile out of it, ReadFile into it (1 MB, across pages)
  {
    char path[MAX_PATH], dir[MAX_PATH];
    GetTempPathA(sizeof dir, dir);
    GetTempFileNameA(dir, "pgd", 0, path);
    uint8_t *src = p + 0x200000 + 123, *dst = p + 0x400000 + 77;
    for (size_t i = 0; i < (1 << 20); i++) src[i] = (uint8_t)(mix(i) >> 13);
    HANDLE f = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_TEMPORARY, NULL);
    DWORD n = 0, m = 0;
    BOOL w = WriteFile(f, src, 1 << 20, &n, NULL);
    SetFilePointer(f, 0, NULL, FILE_BEGIN);
    BOOL r = ReadFile(f, dst, 1 << 20, &m, NULL);
    CloseHandle(f);
    DeleteFileA(path);
    CHECK(w && r && n == (1 << 20) && m == (1 << 20) && !memcmp(src, dst, 1 << 20), "file I/O (%d %lu, %d %lu)", w, n, r, m);
    printf("WriteFile/ReadFile: ok\n");
  }

  // synchronization objects in paged memory
  sh = (struct shared *)(p + 0x600000 + 40);
  memset(sh, 0, sizeof *sh);
  InitializeCriticalSection(&sh->cs);
  InitializeSRWLock(&sh->srw);
  InitializeConditionVariable(&sh->cv);
  HANDLE th[THREADS];
  for (int i = 0; i < THREADS; i++) th[i] = CreateThread(NULL, 0, worker, (void *)(intptr_t)i, 0, NULL);
  WaitForMultipleObjects(THREADS, th, TRUE, INFINITE);
  for (int i = 0; i < THREADS; i++) CloseHandle(th[i]);
  CHECK(sh->counter == THREADS * ITERS, "atomics: %lld", (long long)sh->counter);
  CHECK(sh->cs_count == THREADS * ITERS, "critical section: %llu", (unsigned long long)sh->cs_count);
  CHECK(sh->handoffs == THREADS * 50, "condition variable: %d", sh->handoffs);
  printf("atomics, critical section, SRW + condition variable: ok\n");

  HANDLE wt = CreateThread(NULL, 0, waker, NULL, 0, NULL);
  LONG zero32 = 0;
  while (sh->wake_word == 0) WaitOnAddress((void *)&sh->wake_word, &zero32, sizeof zero32, 5000);
  WaitForSingleObject(wt, INFINITE);
  CloseHandle(wt);
  printf("WaitOnAddress: ok\n");

  // decommit a range, commit it again: zeros
  uint8_t *d = p + 0x1000000;
  memset(d, 0x77, 0x40000);
  CHECK(VirtualFree(d, 0x20000, MEM_DECOMMIT), "decommit");
  CHECK(VirtualAlloc(d, 0x20000, MEM_COMMIT, PAGE_READWRITE) == d, "recommit");
  int dz = 1;
  for (size_t i = 0; i < 0x20000; i++) if (d[i]) { dz = 0; break; }
  CHECK(dz, "recommitted memory isn't zero");
  CHECK(d[0x20000] == 0x77, "the rest kept its data");
  printf("decommit/recommit: ok\n");

  DWORD old = 0;
  CHECK(VirtualProtect(p + 0x2000000, 0x10000, PAGE_READONLY, &old) && old == PAGE_READWRITE, "protect read-only");
  CHECK(VirtualProtect(p + 0x2000000, 0x10000, PAGE_READWRITE, &old) && old == PAGE_READONLY, "protect back");
  MEMORY_BASIC_INFORMATION mbi;
  CHECK(VirtualQuery(p + 0x100, &mbi, sizeof mbi) && mbi.AllocationBase == p && mbi.State == MEM_COMMIT, "VirtualQuery");
  printf("VirtualProtect/VirtualQuery: ok\n");

  // the heap's big blocks, and malloc's
  uint8_t *h = HeapAlloc(GetProcessHeap(), 0, 64 << 20);
  uint8_t *m2 = malloc(48 << 20);
  printf("HeapAlloc 64 MB at %p, malloc 48 MB at %p\n", (void *)h, (void *)m2);
  CHECK(h && m2, "big heap blocks");
  if (h && m2) {
    for (size_t i = 0; i < (64 << 20); i += 4096) h[i] = (uint8_t)i;
    memcpy(m2, h, 48 << 20);
    int hc = 1;
    for (size_t i = 0; i < (48 << 20); i += 4096) if (m2[i] != (uint8_t)i) { hc = 0; break; }
    CHECK(hc, "heap blocks' data");
  }
  HeapFree(GetProcessHeap(), 0, h);
  free(m2);

  int pat2 = 1;
  for (size_t i = (0x2000000 / 8 + 508) / 509 * 509; i < len / 8; i += 509) if (((uint64_t *)p)[i] != mix(i)) { pat2 = 0; CHECK(0, "pattern again at %zx", i * 8); break; }
  if (pat2) printf("pattern again: ok\n");

  // decommit 4 KB inside a 64 KB paged page: its neighbours keep their data
  // (the pager dropped whole pages: Wine's heap lost live blocks)
  {
    uint8_t *q = p + 0x3000000;
    memset(q, 0x5c, 0x20000);
    CHECK(VirtualFree(q + 0x8000, 0x1000, MEM_DECOMMIT), "decommit 4 KB");
    int kept = 1;
    for (size_t i = 0; i < 0x20000; i++) {
      if (i >= 0x8000 && i < 0x9000) continue;
      if (q[i] != 0x5c) { kept = 0; CHECK(0, "4 KB decommit took its neighbour at +%zx", i); break; }
    }
    CHECK(VirtualAlloc(q + 0x8000, 0x1000, MEM_COMMIT, PAGE_READWRITE) == q + 0x8000, "recommit 4 KB");
    int z = 1;
    for (size_t i = 0x8000; i < 0x9000; i++) if (q[i]) { z = 0; break; }
    CHECK(z, "recommitted 4 KB isn't zero");
    if (kept && z) printf("4 KB decommit: ok\n");
  }

  CHECK(VirtualFree(p, 0, MEM_RELEASE), "release");
  printf(fails ? "FAIL (%d)\n" : "PASS\n", fails);
  return fails != 0;
}
