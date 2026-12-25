// paged memory: an overlapping memmove (musl: std; rep movsb) in memory above 4 GB
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
int main(void) {
  uint8_t *p = mmap(NULL, 128 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  printf("at %p\n", (void *)p);
  for (int i = 0; i < 200000; i++) p[0x80000 + i] = (uint8_t)(i * 7);
  memmove(p + 0x80000 + 1000, p + 0x80000, 150000);
  int bad = 0;
  for (int i = 0; i < 150000; i++) if (p[0x80000 + 1000 + i] != (uint8_t)(i * 7)) { if (bad++ < 5) printf("  at %d: %02x, want %02x\n", i, p[0x80000 + 1000 + i], (uint8_t)(i * 7)); }
  printf("%d bad\n", bad);
  return bad != 0;
}
