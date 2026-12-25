// mmap/munmap churn like UE4's allocator through Wine (a big game in game: ~250 mmap +
// ~250 munmap a second, ~1 ms each round trip): first a few thousand mappings
// (a big game's address space has that many), then map, touch, unmap loops by size.
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <sys/mman.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
int main(void) {
  static void *keep[3000];
  for (int i = 0; i < 3000; i++) { // (alternating protections: they don't merge into one)
    keep[i] = mmap(0, 65536 * (1 + i % 3), (i & 1) ? PROT_READ | PROT_WRITE : PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (keep[i] == MAP_FAILED) { printf("keep %d failed\n", i); return 1; }
  }
  const size_t sizes[] = { 65536, 1 << 20, 10 << 20 };
  for (int s = 0; s < 3; s++) {
    const int n = s == 2 ? 200 : 1000;
    double tm = 0, tu = 0, tt = 0;
    for (int i = 0; i < n; i++) {
      double t0 = now();
      volatile uint8_t *p = mmap(0, sizes[s], PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
      double t1 = now();
      if (p == MAP_FAILED) { printf("mmap failed\n"); return 1; }
      for (size_t o = 0; o < sizes[s]; o += 4096) p[o + (o & 4095 ? 0 : 2048)] = 1;
      double t2 = now();
      munmap((void *)p, sizes[s]);
      double t3 = now();
      tm += t1 - t0; tt += t2 - t1; tu += t3 - t2;
    }
    printf("%zu KB: mmap %.1f us, touch %.1f us, munmap %.1f us (each, %d)\n", sizes[s] >> 10, 1e3 * tm / n, 1e3 * tt / n, 1e3 * tu / n, n);
  }
  return 0;
}
