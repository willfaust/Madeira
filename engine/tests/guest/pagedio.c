// pagedio: write()/writev() from paged memory (big mmaps go above 4 GB),
// written and never-touched buffers, read back and checked (kernel.js
// copyIn, pager.js read's zero pages)
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include <unistd.h>
#define MB (1 << 20)
int main(void) {
  size_t n = 96 * MB;
  unsigned char *a = mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  unsigned char *z = mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  printf("pagedio: buffers at %p and %p\n", a, z);
  for (size_t i = 0; i < n; i += 4096) a[i] = (unsigned char)(i >> 12), a[i + 7] = 0x5a;
  int fd = open("/tmp/pagedio.bin", O_CREAT | O_TRUNC | O_RDWR, 0644);
  if (fd < 0) { perror("open"); return 1; }
  size_t chunk = 1 * MB, bad = 0;
  for (size_t o = 0; o < 16 * MB; o += chunk) if (write(fd, a + o, chunk) != (ssize_t)chunk) { perror("write"); return 1; }
  for (size_t o = 0; o < 16 * MB; o += chunk) if (write(fd, z + o, chunk) != (ssize_t)chunk) { perror("write z"); return 1; }
  struct iovec iov[2] = { { a + 32 * MB, chunk }, { z + 48 * MB, chunk } };
  if (writev(fd, iov, 2) != (ssize_t)(2 * chunk)) { perror("writev"); return 1; }
  unsigned char *back = malloc(34 * MB);
  if (pread(fd, back, 34 * MB, 0) != 34 * MB) { perror("pread"); return 1; }
  size_t b1 = 0, b2 = 0, b3 = 0, b4 = 0, first = (size_t)-1;
  for (size_t i = 0; i < 16 * MB; i++) if (back[i] != a[i]) { b1++; if (first == (size_t)-1) first = i; }
  for (size_t i = 16 * MB; i < 32 * MB; i++) if (back[i]) b2++;
  for (size_t i = 0; i < chunk; i++) if (back[32 * MB + i] != a[32 * MB + i] || back[33 * MB + i]) b3++;
  for (size_t i = 0; i < n; i += 4096) if (a[i] != (unsigned char)(i >> 12) || a[i + 7] != 0x5a) b4++;
  printf("pagedio: written %zu (first at %zx: got %02x want %02x), zeros %zu, writev %zu, buffer itself %zu\n", b1, first, first != (size_t)-1 ? back[first] : 0, first != (size_t)-1 ? a[first] : 0, b2, b3, b4);
  bad = b1 + b2 + b3 + b4;
  printf("pagedio: %s (%zu bad bytes)\n", bad ? "FAIL" : "PASS", bad);
  return bad != 0;
}
