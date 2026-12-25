// 32-bit Windows code under Wine's WoW64: exceptions, threads, fibers, thread
// contexts, APCs, callbacks, a window. Prints a line a check and "wow32: ok"
// at the end. (tests/build-guest-tests.sh builds it for i386.)
//   wow32.exe [window milliseconds [null]]
#define _WIN32_WINNT 0x0601
#include <windows.h>
#include <float.h>
#include <math.h>
#include <process.h>
#include <setjmp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static int bad;
static void check(const char* what, uint32_t got, uint32_t want) {
  if (got != want) bad = 1;
  printf("%s %#x%s\n", what, got, got == want ? "" : " WRONG");
  fflush(stdout);
}

// --- frame-based SEH, by hand: a record on the stack, at fs:0 ---
struct frame {
  EXCEPTION_REGISTRATION_RECORD rec;
  jmp_buf env;
  DWORD code;
  void* address;
};
static EXCEPTION_DISPOSITION __cdecl on_exception(EXCEPTION_RECORD* e, void* f, CONTEXT* c, void* d) {
  struct frame* fr = f;
  if (e->ExceptionFlags & (EXCEPTION_UNWINDING | EXCEPTION_EXIT_UNWIND)) return ExceptionContinueSearch;
  fr->code = e->ExceptionCode;
  fr->address = e->ExceptionAddress;
  RtlUnwind(f, NULL, e, NULL);
  longjmp(fr->env, 1);
}
static __thread struct frame last;
static void guarded(void (*fn)(void)) {
  struct frame fr;
  fr.code = 0;
  fr.rec.Handler = (void*)on_exception;
  fr.rec.Next = (void*)__readfsdword(0);
  __writefsdword(0, (DWORD)&fr.rec);
  if (!setjmp(fr.env)) fn();
  __writefsdword(0, (DWORD)fr.rec.Next);
  last = fr;
}
static void raise_it(void) { RaiseException(0xe0001234, 0, 0, NULL); }
static void raise_deep(void) {
  struct frame fr; // (a frame that passes it on, unwound over)
  fr.rec.Handler = (void*)on_exception;
  guarded(raise_it);
  RaiseException(0xe0005678, 0, 0, NULL);
}
static void breakpoint(void) { __asm__("int3"); }
static void illegal(void) { __asm__("ud2"); }
static void privileged(void) { __asm__("cli"); }
static volatile int zero, some = 50;
static void divide(void) { some = some / zero; }
static void null_read(void) { zero = *(volatile int*)0x10; }

// --- a vectored handler that repairs the context ---
static int repaired;
static LONG WINAPI on_vectored(EXCEPTION_POINTERS* p) {
  CONTEXT* c = p->ContextRecord;
  if (p->ExceptionRecord->ExceptionCode != EXCEPTION_ILLEGAL_INSTRUCTION) return EXCEPTION_CONTINUE_SEARCH;
  repaired++;
  c->Eax += 40;
  c->Eip += 2;
  return EXCEPTION_CONTINUE_EXECUTION;
}
static uint32_t with_ud2(uint32_t x) {
  __asm__("fldpi; cmp %0, %0; ud2; jne 1f; add $1, %0; 1: fstp %%st(0)" : "+a"(x) : : "cc");
  return x;
}

// --- threads ---
static CRITICAL_SECTION cs;
static LONG counter, plain;
static DWORD tls;
static __thread int tvar = 5;
static unsigned __stdcall worker(void* arg) {
  const int n = (int)(intptr_t)arg;
  TlsSetValue(tls, arg);
  tvar += n;
  for (int i = 0; i < 20000; i++) {
    InterlockedIncrement(&counter);
    EnterCriticalSection(&cs);
    plain++;
    LeaveCriticalSection(&cs);
    if (i % 5000 == 0) Sleep(1);
  }
  guarded(raise_it);
  return last.code == 0xe0001234 && TlsGetValue(tls) == arg && tvar == 5 + n ? 100 + n : 0;
}
static volatile LONG spin_on = 1, spun;
static DWORD WINAPI spinner(void* arg) {
  while (spin_on) { spun++; if (!(spun & 1023)) SwitchToThread(); }
  return 0;
}
static int apcs;
static void CALLBACK on_apc(ULONG_PTR x) { apcs += x; }
static void* main_fiber;
static int fiber_sum;
static void CALLBACK fiber(void* arg) {
  for (int i = 0;; i++) { fiber_sum += (int)(intptr_t)arg + i; SwitchToFiber(main_fiber); }
}

// --- callbacks and a window ---
static int __cdecl compare(const void* a, const void* b) { return *(const int*)a - *(const int*)b; }
static int painted, timers;
static LRESULT CALLBACK wndproc(HWND h, UINT m, WPARAM w, LPARAM l) {
  switch (m) {
  case WM_PAINT: {
    PAINTSTRUCT ps;
    HDC dc = BeginPaint(h, &ps);
    RECT r;
    GetClientRect(h, &r);
    HBRUSH b = CreateSolidBrush(RGB(40, 90, 200));
    FillRect(dc, &r, b);
    DeleteObject(b);
    SetTextColor(dc, RGB(255, 255, 255));
    SetBkMode(dc, TRANSPARENT);
    DrawTextA(dc, "32-bit window", -1, &r, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
    EndPaint(h, &ps);
    painted++;
    return 0;
  }
  case WM_TIMER:
    timers++;
    return 0;
  case WM_USER + 1: return w + l;
  case WM_USER + 2: raise_it();
  }
  return DefWindowProcA(h, m, w, l);
}
static HWND window;
static void send_raise(void) { SendMessageA(window, WM_USER + 2, 0, 0); }

static BOOL CALLBACK count_window(HWND h, LPARAM l) { ++*(int*)l; return TRUE; }

int main(int argc, char** argv) {
  check("pointer size", sizeof(void*), 4);
  guarded(raise_it);
  check("RaiseException", last.code, 0xe0001234);
  guarded(raise_deep);
  check("nested", last.code, 0xe0005678);
  guarded(breakpoint);
  check("int3", last.code, EXCEPTION_BREAKPOINT);
  check("int3 at", (char*)last.address - (char*)breakpoint < 16, 1);
  guarded(illegal);
  check("ud2", last.code, EXCEPTION_ILLEGAL_INSTRUCTION);
  guarded(privileged);
  check("cli", last.code, EXCEPTION_PRIV_INSTRUCTION);
  void* v = AddVectoredExceptionHandler(1, on_vectored);
  check("repaired", with_ud2(1), 42);
  RemoveVectoredExceptionHandler(v);
  guarded(divide);
  check("divide by zero", last.code, EXCEPTION_INT_DIVIDE_BY_ZERO);
  if (argc > 2) { // (with the translator's null32=1)
    guarded(null_read);
    check("null", last.code, EXCEPTION_ACCESS_VIOLATION);
    check("bad pointer", IsBadReadPtr((void*)0x20, 4) != 0, 1);
    check("good pointer", IsBadReadPtr(&argc, 4), 0);
  }
  int seven = 7;
  check("float", (uint32_t)(sqrt(seven * 7.0) * 100 + 0.5), 700);
  _controlfp(_RC_DOWN, _MCW_RC);
  const double x = 2.7;
  int32_t n;
  __asm__("fldl %1; fistpl %0" : "=m"(n) : "m"(x));
  check("rounding", n, 2);
  _controlfp(_RC_NEAR, _MCW_RC);

  InitializeCriticalSection(&cs);
  tls = TlsAlloc();
  HANDLE th[8];
  for (int i = 0; i < 8; i++) th[i] = (HANDLE)_beginthreadex(NULL, 0, worker, (void*)(intptr_t)(i + 1), 0, NULL);
  check("wait", WaitForMultipleObjects(8, th, TRUE, 60000), 0);
  uint32_t codes = 0;
  for (int i = 0; i < 8; i++) { DWORD c; GetExitCodeThread(th[i], &c); codes += c; CloseHandle(th[i]); }
  check("counter", counter, 160000);
  check("locked", plain, 160000);
  check("exit codes", codes, 836);

  HANDLE s = CreateThread(NULL, 0, spinner, NULL, 0, NULL);
  while (spun < 100) Sleep(1);
  CONTEXT c = {.ContextFlags = CONTEXT_FULL};
  check("suspend", SuspendThread(s), 0);
  check("context", GetThreadContext(s, &c), 1);
  check("its cs", c.SegCs, 0x23);
  check("its stack", c.Esp > 0x10000 && c.Eip > 0x10000, 1);
  LONG was = spun;
  Sleep(50);
  check("stopped", spun - was, 0);
  check("set context", SetThreadContext(s, &c), 1);
  check("resume", ResumeThread(s), 1);
  for (int i = 0; i < 200 && spun == was; i++) Sleep(5);
  check("goes on", spun != was, 1);
  spin_on = 0;
  check("ends", WaitForSingleObject(s, 10000), 0);

  QueueUserAPC(on_apc, GetCurrentThread(), 3);
  QueueUserAPC(on_apc, GetCurrentThread(), 4);
  check("SleepEx", SleepEx(1000, TRUE), WAIT_IO_COMPLETION);
  check("APCs", apcs, 7);

  main_fiber = ConvertThreadToFiber(NULL);
  void *f1 = CreateFiber(0, fiber, (void*)10), *f2 = CreateFiber(0, fiber, (void*)100);
  for (int i = 0; i < 3; i++) { SwitchToFiber(f1); SwitchToFiber(f2); }
  check("fibers", fiber_sum, 336);

  int v9[9] = {5, 3, 8, 1, 9, 2, 7, 4, 6};
  qsort(v9, 9, sizeof(int), compare);
  check("qsort", v9[0] * 100 + v9[8], 109);

  WNDCLASSA wc = {.lpfnWndProc = wndproc, .hInstance = GetModuleHandleA(NULL), .lpszClassName = "wow32", .hCursor = LoadCursorA(NULL, (LPCSTR)IDC_ARROW)};
  check("class", RegisterClassA(&wc) != 0, 1);
  window = CreateWindowA("wow32", "32-bit window", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 100, 80, 400, 250, NULL, NULL, wc.hInstance, NULL);
  if (window) {
    check("SendMessage", SendMessageA(window, WM_USER + 1, 30, 12), 42);
    guarded(send_raise);
    check("raised in wndproc", last.code, 0xe0001234);
    SetTimer(window, 1, 20, NULL);
    const DWORD from = GetTickCount(), ms = argc > 1 ? atoi(argv[1]) : 1000;
    MSG m;
    while (GetTickCount() - from < ms || (timers < 3 && GetTickCount() - from < 30000)) { // (however slow the machine)
      while (PeekMessageA(&m, NULL, 0, 0, PM_REMOVE)) { TranslateMessage(&m); DispatchMessageA(&m); }
      Sleep(5);
    }
    check("painted", painted > 0, 1);
    check("timers", timers > 2, 1);
    int n = 0;
    EnumWindows(count_window, (LPARAM)&n);
    check("windows", n > 0, 1);
    DestroyWindow(window);
  } else printf("no window (error %lu)\n", GetLastError());
  puts(bad ? "wow32: WRONG" : "wow32: ok");
  return bad;
}
