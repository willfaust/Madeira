/* Windows exceptions under Wine as WebAssembly: the thread-naming exception
 * games raise (0x406D1388) caught by a vectored handler and by __try/__except,
 * and an access violation caught by __try/__except. */
#include <windows.h>
#include <stdio.h>

static LONG CALLBACK veh(EXCEPTION_POINTERS *e) {
  if (e->ExceptionRecord->ExceptionCode == 0x406D1388) {
    printf("veh: thread name exception, rip %p\n", (void *)e->ContextRecord->Rip);
    return EXCEPTION_CONTINUE_EXECUTION;
  }
  return EXCEPTION_CONTINUE_SEARCH;
}

#pragma pack(push, 8)
typedef struct { DWORD dwType; LPCSTR szName; DWORD dwThreadID; DWORD dwFlags; } THREADNAME_INFO;
#pragma pack(pop)

static void name_thread(const char *name) {
  THREADNAME_INFO info = { 0x1000, name, (DWORD)-1, 0 };
  __try {
    RaiseException(0x406D1388, 0, sizeof(info) / sizeof(ULONG_PTR), (ULONG_PTR *)&info);
  } __except (EXCEPTION_EXECUTE_HANDLER) {
    printf("__except: caught 0x%lx\n", GetExceptionCode());
  }
}

int main(void) {
  volatile char guard[64] = "the stack after this call should be intact";
  PVOID h = AddVectoredExceptionHandler(1, veh);
  THREADNAME_INFO info = { 0x1000, "vectored thread", (DWORD)-1, 0 };
  RaiseException(0x406D1388, 0, sizeof(info) / sizeof(ULONG_PTR), (ULONG_PTR *)&info);
  printf("1 after the vectored handler: ok\n");
  RemoveVectoredExceptionHandler(h);
  name_thread("seh thread");
  printf("2 after __try/__except: ok\n");
  __try {
    *(volatile int *)16 = 1;
  } __except (EXCEPTION_EXECUTE_HANDLER) {
    printf("3 access violation caught: 0x%lx\n", GetExceptionCode());
  }
  printf("guard: %s\n", (const char *)guard);
  return 0;
}
