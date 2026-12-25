#include <stdio.h>
#include <asm/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>
static unsigned long buf[16];
int main(void) {
  buf[6] = 0x1122334455667788ul; /* at 0x30 */
  long r = syscall(SYS_arch_prctl, ARCH_SET_GS, buf);
  unsigned long v, w;
  __asm__ volatile("movq %%gs:0x30,%0" : "=r"(v));
  __asm__ volatile("movq %%fs:0,%0" : "=r"(w));
  printf("arch_prctl=%ld gs:0x30=%#lx (want 0x1122334455667788) fs:0=%#lx\n", r, v, w);
  return v != 0x1122334455667788ul;
}
