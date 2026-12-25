// Paged memory costs: small memcpy/memset (rep movs/stos) and a load/store
// loop, in flat memory and above 4 GB. Prints ms for each.
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <sys/mman.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static void run(const char *name, uint8_t *p) {
  double t0 = now();
  for (int i = 0; i < 200000; i++) { memcpy(p + 4096 + (i & 1023) * 64, p + (i & 255) * 16, 256); memset(p + 200000 + (i & 511) * 32, i, 128); }
  double t1 = now();
  volatile uint64_t s = 0;
  for (int r = 0; r < 20; r++) for (size_t i = 0; i < (8 << 20) / 8; i += 4) { ((uint64_t *)p)[i] += i; s += ((uint64_t *)p)[i + 1]; }
  double t2 = now();
  printf("%s: memcpy/memset %.0f ms, load/store loop (8 MB x 20) %.0f ms\n", name, t1 - t0, t2 - t1);
}
int main(void) {
  uint8_t *flat = mmap(NULL, 16 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  uint8_t *high = mmap(NULL, 128 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  printf("flat %p, high %p\n", (void *)flat, (void *)high);
  run("flat", flat);
  run("high", high);
  run("flat", flat);
  run("high", high);
  return 0;
}
