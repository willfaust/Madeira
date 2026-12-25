// Paged guest memory test (docs/WEB_ENGINE.md): maps memory big enough to
// be placed above 4 GB, and checks that the guest sees ordinary memory there:
// loads and stores of every size, accesses across 64 KB pages, rep movs/stos
// (memcpy/memset), SSE, atomics, read() and write() into and out of it, a
// futex, another thread, and more of it than the pager's frame pool holds
// (pages evicted and brought back). Prints one line per check, then PASS or
// FAIL.
//   paged [MB]   (default 256)
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <emmintrin.h>
#include <sys/mman.h>

static int fails;
#define CHECK(cond, ...) do { if (!(cond)) { fails++; printf("  FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

static uint64_t mix(uint64_t x) {
  x ^= x >> 33; x *= 0xff51afd7ed558ccdull; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ull; x ^= x >> 33;
  return x;
}

static volatile uint64_t *shared;
static void *worker(void *arg) {
  uint64_t n = (uint64_t)(uintptr_t)arg;
  for (uint64_t i = 0; i < n; i++) __atomic_fetch_add(shared, 1, __ATOMIC_SEQ_CST);
  return NULL;
}

int main(int argc, char **argv) {
  const size_t mb = argc > 1 ? strtoul(argv[1], NULL, 10) : 256, len = mb << 20;
  uint8_t *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED) { printf("mmap failed\n"); return 1; }
  printf("mapped %zu MB at %p (%s 4 GB)\n", mb, (void *)p, (uintptr_t)p >> 32 ? "above" : "below");

  // fresh memory reads as zero
  int zero = 1;
  for (size_t i = 0; i < len; i += 4093) if (p[i]) { zero = 0; break; }
  CHECK(zero, "fresh memory isn't zero");
  printf("zero: ok\n");

  // every size, at every alignment, across a 64 KB boundary
  for (size_t base = 0x10000 - 20; base < 0x10000 + 20; base++) {
    *(uint8_t *)(p + base) = 0x5a;
    CHECK(*(volatile uint8_t *)(p + base) == 0x5a, "u8 at %zx", base);
    *(uint16_t *)(p + base) = 0x1234;
    CHECK(*(volatile uint16_t *)(p + base) == 0x1234, "u16 at %zx", base);
    *(uint32_t *)(p + base) = 0x89abcdefu;
    CHECK(*(volatile uint32_t *)(p + base) == 0x89abcdefu, "u32 at %zx", base);
    *(uint64_t *)(p + base) = 0x0123456789abcdefull;
    CHECK(*(volatile uint64_t *)(p + base) == 0x0123456789abcdefull, "u64 at %zx", base);
    __m128i v = _mm_set_epi64x(0x1111222233334444ll, 0x5555666677778888ll);
    _mm_storeu_si128((__m128i *)(p + base), v);
    __m128i w = _mm_loadu_si128((const __m128i *)(p + base));
    CHECK(_mm_movemask_epi8(_mm_cmpeq_epi8(v, w)) == 0xffff, "sse at %zx", base);
  }
  printf("sizes and crossings: ok\n");

  // a pattern over the whole mapping, checked back (with a pool smaller than
  // this, pages go out to the app's store and come back)
  for (size_t i = 0; i < len / 8; i += 509) ((uint64_t *)p)[i] = mix(i);
  int pat = 1;
  for (size_t i = 0; i < len / 8; i += 509) if (((uint64_t *)p)[i] != mix(i)) { pat = 0; CHECK(0, "pattern at %zx", i * 8); break; }
  if (pat) printf("pattern over %zu MB: ok\n", mb);

  // memset and memcpy (rep stos / movs) across pages, overlapping too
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

  // one instruction reading one page and writing another that shares its TLB
  // entry (pages 0x41 apart: backend.cpp GuestAddr's hash): movsl, not rep
  if (len >= 0x800000) {
    uint32_t *src = (uint32_t *)(p + 0x100000), *dst = (uint32_t *)(p + 0x100000 + 0x410000);
    for (int i = 0; i < 64; i++) src[i] = 0xc0de0000u + i;
    uint32_t *s = src, *d = dst;
    for (int i = 0; i < 64; i++) __asm__ volatile("movsl" : "+S"(s), "+D"(d) : : "memory");
    int ok = 1;
    for (int i = 0; i < 64; i++) if (dst[i] != 0xc0de0000u + i) { ok = 0; break; }
    CHECK(ok, "movsl across pages sharing a TLB entry");
    printf("TLB conflict: ok\n");
  }

  // read() into it, write() out of it
  int fd = open("/test/hello.c", O_RDONLY);
  if (fd >= 0) {
    uint8_t flat[4096];
    ssize_t n = read(fd, flat, sizeof flat);
    lseek(fd, 0, SEEK_SET);
    ssize_t m = read(fd, p + 0x2fff0, sizeof flat);
    CHECK(n > 0 && n == m && !memcmp(flat, p + 0x2fff0, n), "read into paged memory (%zd, %zd)", n, m);
    close(fd);
    int out = open("/tmp/paged.out", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    ssize_t w = write(out, p + 0x2fff0, n);
    close(out);
    out = open("/tmp/paged.out", O_RDONLY);
    ssize_t r = read(out, flat, sizeof flat);
    close(out);
    CHECK(w == n && r == n && !memcmp(flat, p + 0x2fff0, n), "write from paged memory (%zd, %zd)", w, r);
    printf("read/write: ok\n");
  }

  // atomics from two threads
  shared = (volatile uint64_t *)(p + 0x50000);
  *shared = 0;
  pthread_t th;
  pthread_create(&th, NULL, worker, (void *)(uintptr_t)100000);
  worker((void *)(uintptr_t)100000);
  pthread_join(th, NULL);
  CHECK(*shared == 200000, "atomics: %llu", (unsigned long long)*shared);
  printf("atomics: ok\n");

  // the pattern again, after all that
  int pat2 = 1;
  for (size_t i = (0x100000 / 8 + 508) / 509 * 509; i < len / 8; i += 509) if (((uint64_t *)p)[i] != mix(i)) { pat2 = 0; CHECK(0, "pattern again at %zx", i * 8); break; }
  if (pat2) printf("pattern again: ok\n");

  munmap(p, len);
  printf(fails ? "FAIL (%d)\n" : "PASS\n", fails);
  return fails != 0;
}
