// Objects that straddle 64 KB pages, in paged memory under eviction: each
// thread updates its own array of 104-byte objects (so every 630th or so
// crosses) field by field, in one function each, with branches between the
// fields, and a shadow in small (flat) pieces the same way; then compares.
// Also one straddling object updated over and over (backend.h GroupExit).
//   groupcross [MB] [threads] [rounds]   (defaults 64 4 3)
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <emmintrin.h>
typedef struct { uint64_t a, b; uint32_t c, d; float v[4]; uint16_t s[4]; uint8_t t[8]; double x; uint64_t n, e, f, g, h; } Obj; // 104
_Static_assert(sizeof(Obj) == 104, "size");
static uint8_t *base;
static size_t slice;
static int rounds, fails;
__attribute__((noinline)) static uint64_t step(Obj *o, uint64_t k) {
  uint64_t r = o->a + k;
  o->b ^= r * 0x9e3779b97f4a7c15ull;
  if (r & 1) { o->c += (uint32_t)r; o->s[1]++; } else { o->d -= (uint32_t)r; o->t[3] ^= 0x5a; }
  _mm_storeu_ps(o->v, _mm_add_ps(_mm_loadu_ps(o->v), _mm_set1_ps(1.0f)));
  if (o->n % 3 == 0) o->x += 0.5; else o->e += o->b >> 7;
  o->n++;
  o->a = r ^ o->e;
  for (int i = 0; i < 4; i++) { o->s[i] += (uint16_t)(k >> i); o->g += o->s[i]; } // (a loop, the base kept)
  o->f = o->g ^ o->a;
  return o->f + o->c + o->d + o->t[3];
}
static void *worker(void *arg) {
  const int id = (int)(intptr_t)arg;
  uint8_t *p = base + id * slice + 8 * id;
  const size_t n = (slice - 128) / sizeof(Obj), step_ = n / 1500 | 1; // (every so many: a shadow of all would be as big)
  Obj *all = (Obj *)p;
  Obj *shadow = calloc(1501, sizeof(Obj));
  size_t *idx = malloc(1501 * sizeof(size_t)), m = 0, crossing = 0;
  for (size_t i = 0; i < n && m < 1500; i++) {
    const uintptr_t at = (uintptr_t)&all[i];
    const int x = (at >> 16) != ((at + sizeof(Obj) - 1) >> 16);
    if (x || i % step_ == 0) { idx[m++] = i; crossing += x; }
  }
  uint64_t sum = 0, want = 0;
  for (int r = 0; r < rounds; r++) {
    for (size_t j = 0; j < m; j++) {
      sum += step(&all[idx[j]], r * 31 + j);
      want += step(&shadow[j], r * 31 + j);
    }
    // one that straddles, hot
    size_t h = 0;
    for (size_t j = 0; j < m; j++) { const uintptr_t at = (uintptr_t)&all[idx[j]]; if ((at >> 16) != ((at + 103) >> 16)) { h = j; if (j > (size_t)r * 7) break; } }
    for (int k = 0; k < 3000; k++) { sum += step(&all[idx[h]], k); want += step(&shadow[h], k); }
  }
  for (size_t j = 0; j < m; j++) if (memcmp(&all[idx[j]], &shadow[j], sizeof(Obj))) {
    printf("FAIL: thread %d object %zu at %p differs\n", id, idx[j], (void *)&all[idx[j]]);
    __atomic_add_fetch(&fails, 1, __ATOMIC_SEQ_CST);
    break;
  }
  if (sum != want) { printf("FAIL: thread %d sums %llx, %llx\n", id, (unsigned long long)sum, (unsigned long long)want); __atomic_add_fetch(&fails, 1, __ATOMIC_SEQ_CST); }
  printf("thread %d: %zu objects, %zu straddle\n", id, m, crossing);
  return NULL;
}
int main(int argc, char **argv) {
  const size_t mb = argc > 1 ? strtoul(argv[1], 0, 10) : 64;
  const int n = argc > 2 ? atoi(argv[2]) : 4;
  rounds = argc > 3 ? atoi(argv[3]) : 3;
  base = mmap(NULL, mb << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  slice = ((mb << 20) / n) & ~(size_t)0xffff;
  printf("%zu MB at %p, %d threads, %d rounds\n", mb, (void *)base, n, rounds);
  pthread_t th[16];
  for (int i = 0; i < n; i++) pthread_create(&th[i], NULL, worker, (void *)(intptr_t)i);
  for (int i = 0; i < n; i++) pthread_join(th[i], NULL);
  printf(fails ? "FAIL (%d)\n" : "PASS\n", fails);
  return fails != 0;
}
