// 32-bit code in a 64-bit process, as Wine's WoW64 runs it: far jumps, calls
// and returns and iretq into code segment 0x23 and back, TLS segments
// (set_thread_area through int 0x80, below 4 GB), signals taken in 32-bit
// code, threads. Prints a line a check, "mode32: ok" at the end.
//   mode32 [bench | spin seconds]   (spin: the thread test for so long, to freeze the system in the middle of)
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <ucontext.h>

// call32(function, argument, stack): a 32-bit cdecl function with one
// argument, on a stack below 4 GB, entered with ljmp and left with ljmp.
// The upper halves of the registers are garbage on the way in, as 64-bit code
// leaves them.
uint32_t call32(void* f, uint32_t arg, void* stack);
uint32_t iret32(void* f, uint32_t arg, void* stack); // the same, entered with iretq and left with lret
uint32_t lcall32(uint32_t arg, void* stack);         // lcall to far32, back with lret
int set_tls(void* desc);
__asm__(".text\n"
        ".globl call32\n"
        "call32:\n"
        "  push %rbx; push %rbp; push %r12; push %r13; push %r14; push %r15\n"
        "  mov %rsp, %r14\n"
        "  mov $0xabcdef0100000000, %r12\n"
        "  lea -32(%rdx), %rsp\n"
        "  mov %esi, 4(%rsp)\n"
        "  movl $back32, (%rsp)\n"
        "  mov %edi, 8(%rsp)\n"
        "  movl $0x23, 12(%rsp)\n"
        "  lea 8(%rsp), %r15\n"
        "  mov $0x1111111111111111, %rbx\n"
        "  or %r12, %rax; or %r12, %rcx; or %r12, %rdx; or %r12, %rsi; or %r12, %rdi; or %r12, %rbp\n"
        "  ljmp *(%r15)\n"
        ".code32\n"
        "back32: ljmp *to64\n"
        ".code64\n"
        "back64:\n"
        "  mov %r14, %rsp\n"
        "  pop %r15; pop %r14; pop %r13; pop %r12; pop %rbp; pop %rbx\n"
        "  mov %eax, %eax\n"
        "  ret\n"
        ".globl iret32\n"
        "iret32:\n"
        "  push %rbx; push %rbp; push %r12; push %r13; push %r14; push %r15\n"
        "  mov %rsp, %r14\n"
        "  lea -32(%rdx), %rax\n"
        "  mov %esi, 4(%rax)\n"
        "  movl $lret32, (%rax)\n"
        "  pushq $0x2b\n"
        "  push %rax\n"
        "  pushq $0x202\n"
        "  pushq $0x23\n"
        "  push %rdi\n"
        "  iretq\n"
        ".code32\n"
        "lret32: pushl $0x33; pushl $back64; lret\n"
        "far32: push %ebp; mov %esp, %ebp; mov 12(%ebp), %eax; lea 5(%eax,%eax,2), %eax; pop %ebp; lret\n"
        ".code64\n"
        ".globl lcall32\n"
        "lcall32:\n"
        "  push %r14\n"
        "  mov %rsp, %r14\n"
        "  lea -32(%rsi), %rsp\n"
        "  mov %edi, (%rsp)\n"
        "  lcall *tofar32\n"
        "  mov %r14, %rsp\n"
        "  pop %r14\n"
        "  ret\n"
        ".globl set_tls\n"
        "set_tls: push %rbx; mov $243, %eax; mov %edi, %ebx; int $0x80; pop %rbx; ret\n"
        ".data\n"
        "to64: .long back64; .word 0x33\n"
        "tofar32: .long far32; .word 0x23\n"
        ".text\n");

// The 32-bit side.
extern char sum32[], std32[], fp32[], tls32[], str32[], trap32[], ud32[], div32[], sys32[], wrap32[], mmx32[], flags32[], loop32[], calls32[], wide32[], seg32[], rec32[];
__asm__(".code32\n"
        // sum of 1..n, with push, pop and a 16-bit and an 8-bit register
        "sum32: mov 4(%esp), %ecx; xor %eax, %eax; push %ebx; mov $0xffff0000, %ebx\n"
        "1: add %ecx, %eax; inc %bx; dec %ecx; jnz 1b; sub $0xffff0000, %ebx; cmp 8(%esp), %ebx; je 2f; mov $-1, %eax; 2: pop %ebx; ret\n"
        // stdcall callees (ret n), calls through a register and a table
        "add3: mov 4(%esp), %eax; add 8(%esp), %eax; add 12(%esp), %eax; ret $12\n"
        "std32: push %esi; mov %esp, %esi; pushl $1; pushl $2; pushl 8(%esi); call add3\n"
        "  push %eax; pushl $10; pushl $20; mov $add3, %edx; call *%edx\n"
        "  push %eax; pushl $100; pushl $200; mov $1, %ecx; call *table32-4(,%ecx,4)\n"
        "  cmp %esp, %esi; je 1f; mov $-1, %eax; 1: pop %esi; ret\n"
        // x87 and SSE: (n / 4 + 0.5) * 8, a float result through st(0)
        "half32: fildl 4(%esp); fmull four32; ret\n"
        "fp32: pushl 4(%esp); call half32; add $4, %esp; fadds halfs32; sub $8, %esp; fstpl (%esp)\n"
        "  movsd (%esp), %xmm0; mulsd eight32, %xmm0; cvttsd2si %xmm0, %eax; add $8, %esp; ret\n"
        // the thread's segment: fs:0 + n, stored at fs:4
        "tls32: mov %fs:0, %eax; add 4(%esp), %eax; mov %eax, %fs:4; mov $4, %ecx; mov %fs:(%ecx), %eax; ret\n"
        // rep movs, rep stos, scas through es and ds
        "str32: push %esi; push %edi; mov $msg32, %esi; mov 12(%esp), %edi; mov $6, %ecx; cld; rep movsb\n"
        "  mov 12(%esp), %edi; xor %eax, %eax; mov $-1, %ecx; repne scasb; not %ecx; mov %ecx, %eax; pop %edi; pop %esi; ret\n"
        // int3 in the middle: a handler adds to ecx
        "trap32: mov 4(%esp), %ecx; mov $7, %eax; cmp $7, %eax; int3; jne 1f; lea (%ecx,%eax), %eax; ret; 1: mov $-1, %eax; ret\n"
        "ud32: mov 4(%esp), %eax; ud2; add $1, %eax; ret\n"
        // a division by zero: the handler puts 3 in ecx and it runs again
        "div32: mov 4(%esp), %eax; cltd; xor %ecx, %ecx; mov $77, %edx; xor %edx, %edx; idiv %ecx; imul $100, %edx; add %edx, %eax; ret\n"
        // write(1, msg, 6) with int 0x80
        "sys32: push %ebx; mov $4, %eax; mov $1, %ebx; mov $msg32, %ecx; mov $6, %edx; int $0x80; pop %ebx; ret\n"
        // addresses wrap at 4 GB
        "wrap32: mov 4(%esp), %eax; mov $-16, %ecx; mov 16(%eax,%ecx), %edx; mov $-4, %ecx; add 16(%eax,%ecx,4), %edx; mov %edx, %eax; ret\n"
        "mmx32: movd 4(%esp), %mm0; punpckldq %mm0, %mm0; paddd %mm0, %mm0; psrlq $32, %mm0; movd %mm0, %eax; emms; ret\n"
        // pushfd, popfd, adc, 0x40-0x4f as inc and dec, pushad, popad
        "flags32: mov 4(%esp), %eax; stc; pushfl; clc; popfl; adc $0, %eax; .byte 0x40; .byte 0x48; pushal; xor %eax, %eax; popal; ret\n"
        // selectors: cs << 16 | ds as 32-bit code sees them, direct far jump
        "seg32: ljmp $0x23, $1f; 1: mov %cs, %eax; shl $16, %eax; push %ds; pop %ecx; mov %cx, %ax; ret\n"
        "loop32: mov 4(%esp), %ecx; mov $0x12345, %eax; mov $msg32, %edx\n"
        "1: imul $1664525, %eax, %eax; add $1013904223, %eax; mov %eax, %ebp; shr $27, %ebp; movzbl (%edx,%ebp), %ebp; xor %ebp, %eax; dec %ecx; jnz 1b; ret\n"
        "leaf32: mov 4(%esp), %eax; xor $0x55, %eax; ret $4\n"
        "calls32: push %esi; push %edi; mov 12(%esp), %esi; xor %edi, %edi\n"
        "1: push %esi; call leaf32; add %eax, %edi; dec %esi; jnz 1b; mov %edi, %eax; pop %edi; pop %esi; ret\n"
        // depth n, stdcall
        "rec32: mov 4(%esp), %eax; test %eax, %eax; jz 1f; dec %eax; push %eax; call rec32b; inc %eax; 1: ret\n"
        "rec32b: mov 4(%esp), %eax; test %eax, %eax; jz 1f; dec %eax; push %eax; call rec32b; inc %eax; 1: ret $4\n"
        ".code64\n"
        ".data\n"
        "table32: .long add3\n"
        "msg32: .asciz \"32bit\\n\"; .fill 32\n"
        ".balign 8\n"
        "four32: .double 0.25\n"
        "eight32: .double 8\n"
        "halfs32: .float 0.5\n"
        ".text\n");

static int bad;
static void check(const char* what, uint32_t got, uint32_t want) {
  if (got != want) bad = 1;
  printf("%s %#x%s\n", what, got, got == want ? "" : " WRONG");
}

static volatile int traps;
static void on_signal(int sig, siginfo_t* si, void* p) {
  ucontext_t* uc = p;
  greg_t* g = uc->uc_mcontext.gregs;
  uint16_t seg[4];
  memcpy(seg, &g[REG_CSGSFS], 8);
  traps++;
  if (seg[0] != 0x23 || seg[3] != 0x2b) { printf("signal %d: cs %#x ss %#x\n", sig, seg[0], seg[3]); bad = 1; }
  if (g[REG_RIP] >> 32 || g[REG_RSP] >> 32) { printf("signal %d: rip %#llx rsp %#llx\n", sig, g[REG_RIP], g[REG_RSP]); bad = 1; }
  if (sig == SIGTRAP) {
    if (g[REG_TRAPNO] != 3 || !(g[REG_EFL] & 0x40)) { printf("trapno %lld eflags %#llx\n", g[REG_TRAPNO], g[REG_EFL]); bad = 1; }
    g[REG_RCX] += 1000;
  }
  if (sig == SIGILL) {
    if (si->si_addr != (void*)g[REG_RIP]) bad = 1;
    g[REG_RIP] += 2;
  }
  if (sig == SIGFPE) {
    if (si->si_code != FPE_INTDIV || g[REG_RAX] != 23 || g[REG_RDX] != 0) { printf("rax %lld rdx %lld\n", g[REG_RAX], g[REG_RDX]); bad = 1; }
    g[REG_RCX] = 3;
  }
  uint16_t cs;
  __asm__("mov %%cs, %0" : "=r"(cs));
  if (cs != 0x33) { printf("handler's cs %#x\n", cs); bad = 1; }
}

static char* low(size_t n) { return mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_32BIT, -1, 0); }
struct desc { uint32_t entry, base, limit, flags; };
static struct desc tls_desc; // (static: below 4 GB)
static uint32_t tls_run(uint32_t* area, uint32_t arg, char* stack, int entry) {
  static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_lock(&lock);
  tls_desc = (struct desc){entry, (uint32_t)(uintptr_t)area, 0xfffff, 0x51};
  if (set_tls(&tls_desc)) bad = 1;
  const uint16_t sel = tls_desc.entry * 8 + 3;
  pthread_mutex_unlock(&lock);
  uint64_t base;
  __asm__ volatile("rdfsbase %0" : "=r"(base)); // (musl's thread pointer: back before anything else runs)
  uint32_t r = 0;
  // (and no selector left in fs: set_thread_area would load its base again)
  __asm__ volatile("mov %w1, %%fs\n call call32\n xor %%ecx, %%ecx\n mov %%ecx, %%fs\n wrfsbase %%rbx" : "=a"(r) : "r"((uint32_t)sel), "b"(base), "D"(tls32), "S"((uint64_t)arg), "d"(stack)
                   : "rcx", "r8", "r9", "r10", "r11", "memory", "cc");
  return r;
}
static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}

static double spin_until;
static void* thread(void* p) {
  const uint32_t n = (uint32_t)(uintptr_t)p;
  char* s = low(65536);
  uint32_t* area = (uint32_t*)s;
  for (uint32_t i = 0; spin_until ? now() < spin_until : i < 2000; i++) {
    area[0] = n * 1000000 + i;
    if (tls_run(area, 5, s + 65536, i ? 12 : -1) != area[0] + 5) return (void*)1;
    if (call32(sum32, 100, s + 65536) != 5050) return (void*)2;
    if (call32(std32, i, s + 65536) != i + 333) return (void*)3;
  }
  return NULL;
}
int main(int argc, char** argv) {
  setvbuf(stdout, NULL, _IONBF, 0);
  char* stack = low(1 << 20) + (1 << 20);
  uint32_t data[4] = {3, 0, 0, 0}, *d = (uint32_t*)(stack - (1 << 20));
  memcpy(d, data, 16);
  if (argc > 2) spin_until = now() + atoi(argv[2]);
  else if (argc > 1) {
    for (int k = 0; k < 3; k++) {
      double t0 = now();
      uint32_t r = call32(loop32, 100000000, stack);
      double t1 = now();
      uint32_t c = call32(calls32, 20000000, stack);
      double t2 = now();
      for (int i = 0; i < 200000; i++) call32(sum32, 1, stack);
      double t3 = now();
      printf("loop %.2f ns, call %.2f ns, there and back %.0f ns (%x %x)\n", (t1 - t0) * 10, (t2 - t1) * 50, (t3 - t2) * 5000, r, c);
    }
    return 0;
  }
  uint16_t cs, ss;
  __asm__("mov %%cs, %0; mov %%ss, %1" : "=r"(cs), "=r"(ss));
  check("cs", cs, 0x33);
  check("ss", ss, 0x2b);
  check("sum", call32(sum32, 1000, stack), 500500);
  check("sum through iretq", iret32(sum32, 1000, stack), 500500);
  check("lcall", lcall32(7, stack), 26);
  check("stdcall", call32(std32, 4, stack), 337);
  check("x87 and sse", call32(fp32, 9, stack), 22);
  check("strings", call32(str32, (uint32_t)(uintptr_t)(d + 8), stack), 7);
  check("copied", memcmp(d + 8, "32bit\n", 6), 0);
  check("wrap", call32(wrap32, (uint32_t)(uintptr_t)d, stack), 6);
  check("mmx", call32(mmx32, 21, stack), 42);
  check("flags", call32(flags32, 41, stack), 42);
  check("segments", call32(seg32, 0, stack) >> 16, 0x23);
  check("recursion", call32(rec32, 3000, stack), 3000);
  check("int 0x80", call32(sys32, 0, stack), 6);
  uint32_t* area = d + 64;
  area[0] = 1234;
  check("fs", tls_run(area, 1, stack, -1), 1235);
  check("fs entry", tls_desc.entry, 12);
  check("fs stored", area[1], 1235);

  struct sigaction sa = {.sa_sigaction = on_signal, .sa_flags = SA_SIGINFO | SA_ONSTACK};
  stack_t alt = {.ss_sp = low(65536), .ss_size = 65536};
  sigaltstack(&alt, NULL);
  sigaction(SIGTRAP, &sa, NULL);
  sigaction(SIGILL, &sa, NULL);
  check("int3", call32(trap32, 5, stack), 1012);
  check("ud2", call32(ud32, 5, stack), 6);
  sigaction(SIGFPE, &sa, NULL);
  check("divide by zero", call32(div32, 23, stack), 207);
  check("signals", traps, 3);

  pthread_t th[6];
  for (long i = 0; i < 6; i++) pthread_create(&th[i], NULL, thread, (void*)(i + 1));
  for (int i = 0; i < 6; i++) {
    void* r;
    pthread_join(th[i], &r);
    if (r) { printf("thread %d: %ld\n", i, (long)r); bad = 1; }
  }
  puts(bad ? "mode32: WRONG" : "mode32: ok");
  return bad;
}
