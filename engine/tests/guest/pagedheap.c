// Wine's heap in paged memory under churn: 4 threads each keep a table of
// live blocks (16 B - 256 KB, HeapAlloc/HeapReAlloc/HeapFree at random),
// every block filled with a pattern from its serial, and a linked list
// threaded through the small ones. Every free, realloc and list walk checks.
// With big allocations placed above 4 GB and a small frame pool, this is
// the heap churn a game's load does. PASS/FAIL.
//   pagedheap [seconds]   (default 30)
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define SLOTS 2048
struct blk { struct blk *next; uint64_t serial; size_t size; };
static volatile LONG fails;
static int seconds = 30;

static uint64_t mix(uint64_t x) { x ^= x >> 33; x *= 0xff51afd7ed558ccdull; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ull; return x ^ (x >> 33); }
static void fill(struct blk *b) {
  uint64_t *w = (uint64_t *)(b + 1);
  for (size_t i = 0; i < (b->size - sizeof *b) / 8; i++) w[i] = mix(b->serial * 131 + i);
}
static int check(struct blk *b, const char *what, int id) {
  uint64_t *w = (uint64_t *)(b + 1);
  for (size_t i = 0; i < (b->size - sizeof *b) / 8; i++)
    if (w[i] != mix(b->serial * 131 + i)) {
      if (InterlockedIncrement(&fails) <= 5)
        printf("FAIL: thread %d %s: block %p (serial %llu, %zu bytes) word %zu is %llx, want %llx\n", id, what, (void *)b,
               (unsigned long long)b->serial, b->size, i, (unsigned long long)w[i], (unsigned long long)mix(b->serial * 131 + i));
      return 0;
    }
  return 1;
}

static DWORD WINAPI worker(void *arg) {
  const int id = (int)(intptr_t)arg;
  HANDLE heap = id & 1 ? GetProcessHeap() : HeapCreate(0, 0, 0);
  struct blk **slot = calloc(SLOTS, sizeof *slot), *list = NULL;
  uint64_t seed = 0x9e3779b97f4a7c15ull * (id + 1), serial = (uint64_t)id << 48, ops = 0;
  const DWORD end = GetTickCount() + seconds * 1000;
  while (GetTickCount() < end && !fails) {
    for (int k = 0; k < 256; k++) {
      seed = mix(seed + k);
      const unsigned s = seed % SLOTS;
      struct blk *b = slot[s];
      const size_t size = (seed >> 20) % 8 == 0 ? 4096 + (seed >> 24) % (256 << 10) : 32 + (seed >> 24) % 1024;
      if (!b) {
        b = HeapAlloc(heap, 0, size);
        if (!b) continue;
        b->serial = ++serial; b->size = size & ~7ull; b->next = NULL; fill(b);
        slot[s] = b;
      } else if ((seed >> 40) & 1) {
        if (!check(b, "before realloc", id)) break;
        struct blk *n = HeapReAlloc(heap, 0, b, size);
        if (!n) continue;
        n->serial = ++serial; n->size = size & ~7ull; fill(n);
        slot[s] = n;
      } else {
        if (!check(b, "before free", id)) break;
        HeapFree(heap, 0, b);
        slot[s] = NULL;
      }
      ops++;
    }
    // (a list through the small live blocks, walked and checked)
    list = NULL;
    for (unsigned s = 0; s < SLOTS; s++) if (slot[s] && slot[s]->size < 2048) { slot[s]->next = list; list = slot[s]; }
    for (struct blk *b = list; b && !fails; b = b->next) if (!check(b, "in the list", id)) break;
  }
  for (unsigned s = 0; s < SLOTS; s++) if (slot[s]) { if (!fails) check(slot[s], "at the end", id); HeapFree(heap, 0, slot[s]); }
  printf("thread %d: %llu heap operations\n", id, (unsigned long long)ops);
  return 0;
}

int main(int argc, char **argv) {
  if (argc > 1) seconds = atoi(argv[1]);
  HANDLE th[4];
  for (int i = 0; i < 4; i++) th[i] = CreateThread(NULL, 0, worker, (void *)(intptr_t)i, 0, NULL);
  WaitForMultipleObjects(4, th, TRUE, INFINITE);
  printf(fails ? "FAIL\n" : "PASS\n");
  return fails != 0;
}
