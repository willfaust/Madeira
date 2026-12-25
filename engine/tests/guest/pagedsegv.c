// Paged guest memory: a read of paged addresses nothing is mapped at (a
// region released) is the guest's SIGSEGV, which Wine makes an access
// violation: a vectored handler sees it, skips the load, and the program
// goes on (a DLL probing the address space under SEH does this). PASS/FAIL.
#include <windows.h>
#include <stdio.h>

static volatile int caught;
static volatile ULONG_PTR where, write_flag;

static LONG CALLBACK veh(EXCEPTION_POINTERS *e) {
  if (e->ExceptionRecord->ExceptionCode != EXCEPTION_ACCESS_VIOLATION) return EXCEPTION_CONTINUE_SEARCH;
  caught++;
  write_flag = e->ExceptionRecord->ExceptionInformation[0];
  where = e->ExceptionRecord->ExceptionInformation[1];
  e->ContextRecord->Rip += 3; // (the load below: 48 8b 01)
  return EXCEPTION_CONTINUE_EXECUTION;
}

int main(void) {
  AddVectoredExceptionHandler(1, veh);
  unsigned char *p = VirtualAlloc(NULL, 64 << 20, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
  printf("VirtualAlloc 64 MB at %p (%s 4 GB)\n", (void *)p, (ULONG_PTR)p >> 32 ? "above" : "below");
  p[0x10000] = 7;
  VirtualFree(p, 0, MEM_RELEASE);
  unsigned long long v = 0x1234;
  __asm__ volatile("movq (%%rcx), %%rax" : "+a"(v) : "c"(p + 0x10000) : "memory");
  printf("caught %d at %p (%s), value %llx\n", caught, (void *)where, write_flag ? "write" : "read", v);
  int ok = caught == 1 && where == (ULONG_PTR)(p + 0x10000) && v == 0x1234;
  printf(ok ? "PASS\n" : "FAIL\n");
  return !ok;
}
