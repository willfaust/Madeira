// How much memory a 32-bit Windows program gets, and where: VirtualAlloc
// until it fails, in 64 MB, 1 MB and 64 KB pieces (each piece
// written to with any argument). Built twice, mem32laa with /LARGEADDRESSAWARE.
#include <windows.h>
#include <stdio.h>
int main(int argc, char** argv) {
  SYSTEM_INFO si;
  GetSystemInfo(&si);
  printf("exe at %p, stack at %p, addresses up to %p\n", GetModuleHandleA(NULL), &si, si.lpMaximumApplicationAddress);
  size_t total = 0;
  char *lo = (char*)-1, *hi = 0;
  for (size_t n = 64 << 20; n >= 64 << 10; n = n > 1 << 20 ? 1 << 20 : n > 64 << 10 ? 64 << 10 : 0) {
    size_t k = 0;
    for (char* p; (p = VirtualAlloc(NULL, n, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE)); k++) {
      if (argc > 1) for (size_t i = 0; i < n; i += 4096) p[i] = 1;
      if (p < lo) lo = p;
      if (p + n > hi) hi = p + n;
      total += n;
    }
    printf("%u pieces of %u KB, %u MB in all (%p-%p)\n", (unsigned)k, (unsigned)(n >> 10), (unsigned)(total >> 20), lo, hi);
    fflush(stdout);
    if (n == 64 << 10) break;
  }
  return 0;
}
