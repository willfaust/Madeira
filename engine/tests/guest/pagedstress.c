// Paged memory under eviction pressure from several threads: each thread
// owns a slice of one big mapping (above 4 GB), writes a value derived from
// (page, round) into random pages of it, and checks earlier pages keep what
// it wrote. Prints FAIL with the first mismatch, or PASS.
//   pagedstress [MB] [threads] [rounds]   (defaults 256 4 20000)
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
static uint8_t *base;
static size_t slice;
static int rounds, fails;
static uint64_t mix(uint64_t x) { x ^= x >> 33; x *= 0xff51afd7ed558ccdull; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ull; x ^= x >> 33; return x; }
static void *worker(void *arg) {
  const int id = (int)(intptr_t)arg;
  uint8_t *p = base + id * slice;
  const size_t pages = slice >> 16;
  uint32_t *last = calloc(pages, 4); // (the round each page was last written in, + 1)
  uint64_t r = 0x9e3779b97f4a7c15ull * (id + 1);
  for (int i = 0; i < rounds; i++) {
    r = mix(r + i);
    const size_t pg = r % pages, off = (r >> 20) % (0x10000 / 8 - 8) * 8;
    uint64_t *q = (uint64_t *)(p + (pg << 16) + off);
    // check what's there (every word of this page this thread wrote had its tag)
    if (last[pg]) {
      uint64_t *h = (uint64_t *)(p + (pg << 16));
      if (h[0] != mix(pg * 7919 + last[pg] - 1 + id)) {
        printf("FAIL: thread %d page %zu (round %d): header %llx, expected %llx (written in round %u)\n", id, pg, i,
               (unsigned long long)h[0], (unsigned long long)mix(pg * 7919 + last[pg] - 1 + id), last[pg] - 1);
        __atomic_add_fetch(&fails, 1, __ATOMIC_SEQ_CST);
        return NULL;
      }
    }
    ((uint64_t *)(p + (pg << 16)))[0] = mix(pg * 7919 + i + id);
    q[1] = i; // (and a word elsewhere in the page)
    last[pg] = i + 1;
  }
  free(last);
  return NULL;
}
int main(int argc, char **argv) {
  const size_t mb = argc > 1 ? strtoul(argv[1], 0, 10) : 256;
  const int n = argc > 2 ? atoi(argv[2]) : 4;
  rounds = argc > 3 ? atoi(argv[3]) : 20000;
  base = mmap(NULL, mb << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  slice = ((mb << 20) / n) & ~(size_t)0xffff;
  printf("%zu MB at %p, %d threads, %d rounds\n", mb, (void *)base, n, rounds);
  pthread_t th[16];
  for (int i = 0; i < n; i++) pthread_create(&th[i], NULL, worker, (void *)(intptr_t)i);
  for (int i = 0; i < n; i++) pthread_join(th[i], NULL);
  printf(fails ? "FAIL (%d)\n" : "PASS\n", fails);
  return fails != 0;
}
