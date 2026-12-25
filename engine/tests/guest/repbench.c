// rep movs / rep stos in paged memory: right (against a plain-C model, in flat
// memory: every size, crossing pages, overlapping, backwards), then how long.
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
typedef uint8_t u8; typedef uint64_t u64;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static u64 seed = 88172645463325252ull;
static u64 rnd(void) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed; }
__attribute__((noinline)) static void movs(void *d, const void *s, u64 n, int size, int back) {
  if (back) __asm__ volatile("std");
  switch (size) {
    case 1: __asm__ volatile("rep movsb" : "+D"(d), "+S"(s), "+c"(n) : : "memory"); break;
    case 2: __asm__ volatile("rep movsw" : "+D"(d), "+S"(s), "+c"(n) : : "memory"); break;
    case 4: __asm__ volatile("rep movsl" : "+D"(d), "+S"(s), "+c"(n) : : "memory"); break;
    case 8: __asm__ volatile("rep movsq" : "+D"(d), "+S"(s), "+c"(n) : : "memory"); break;
  }
  if (back) __asm__ volatile("cld");
}
__attribute__((noinline)) static void stos(void *d, u64 v, u64 n, int size, int back) {
  if (back) __asm__ volatile("std");
  switch (size) {
    case 1: __asm__ volatile("rep stosb" : "+D"(d), "+c"(n) : "a"(v) : "memory"); break;
    case 2: __asm__ volatile("rep stosw" : "+D"(d), "+c"(n) : "a"(v) : "memory"); break;
    case 4: __asm__ volatile("rep stosl" : "+D"(d), "+c"(n) : "a"(v) : "memory"); break;
    case 8: __asm__ volatile("rep stosq" : "+D"(d), "+c"(n) : "a"(v) : "memory"); break;
  }
  if (back) __asm__ volatile("cld");
}
int main(void) {
  const u64 N = 128 << 20, M = 1 << 19; // (the paged area; the part the check works in)
  u8 *p = mmap(0, N, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  static u8 model[1 << 19], flat[4096];
  if (p == MAP_FAILED) return 1;
  printf("area at %p\n", (void *)p);
  for (u64 i = 0; i < M; i++) p[i] = model[i] = (u8)rnd();
  for (int i = 0; i < 4096; i++) flat[i] = (u8)rnd();
  int bad = 0;
  for (int k = 0; k < 60000 && !bad; k++) {
    int size = 1 << (rnd() & 3), back = (rnd() & 7) == 0, kind = rnd() % 4;
    u64 n = (rnd() & 3) ? rnd() % 40 : rnd() % 500, len = n * size;
    u64 a = (rnd() & 3) ? rnd() % (M - 8192) + 4096 : ((rnd() % 7 + 1) << 16) - rnd() % 64; // (often at a page's end)
    u64 b = (rnd() & 3) ? rnd() % (M - 8192) + 4096 : a + rnd() % 64 - 32; // (often overlapping)
    if (a + len + 8 > M || b + len + 8 > M || a < 4100 || b < 4100) continue;
    if (kind == 0) { // fill
      u64 v = rnd(); u8 *d = p + a, *m = model + a;
      if (back && len) { d += len - size; m += len - size; }
      stos(d, v, n, size, back);
      for (u64 i = 0; i < n; i++) memcpy(m + (back ? -(long)(i * size) : (long)(i * size)), &v, size);
    } else if (kind == 1 && len <= 4096) { // from flat memory
      movs(p + a, flat, n, size, 0); memcpy(model + a, flat, len);
    } else { // paged to paged, element by element as the CPU does
      u8 *d = p + a, *s = p + b, *md = model + a, *ms = model + b;
      if (back && len) { d += len - size; s += len - size; md += len - size; ms += len - size; }
      movs(d, s, n, size, back);
      for (u64 i = 0; i < n; i++) { long o = back ? -(long)(i * size) : (long)(i * size); u64 t = 0; memcpy(&t, ms + o, size); memcpy(md + o, &t, size); }
    }
    if ((k & 255) == 0 || k > 59000) for (u64 i = 0; i < M; i++) if (p[i] != model[i]) { printf("WRONG at %llx after op %d (kind %d size %d back %d n %llu a %llx b %llx)\n", (unsigned long long)i, k, kind, size, back, (unsigned long long)n, (unsigned long long)a, (unsigned long long)b); bad = 1; break; }
  }
  printf("check: %s\n", bad ? "FAILED" : "ok");
  static const int S[] = {15, 64, 1800};
  for (int j = 0; j < 3; j++) {
    int R = 200000; double t = now();
    for (int i = 0; i < R; i++) movs(p + 64 + (i & 1023) * 16, p + (2 << 16) + (i & 511) * 32, S[j], 1, 0);
    double a = now();
    for (int i = 0; i < R; i++) stos(p + 64 + (i & 1023) * 16, i, S[j], 1, 0);
    double b = now();
    printf("%4d bytes: rep movsb %.0f ns, rep stosb %.0f ns\n", S[j], (a - t) * 1e6 / R, (b - a) * 1e6 / R);
  }
  return bad;
}
