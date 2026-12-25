// wakes.exe [SECONDS [FILE]]: how promptly threads wake each other, and whether each
// wake-up arrives. Pairs of threads play ping-pong, each kind in its own way:
//   events, waited for without a limit; the same with one that never runs out;
//   a condition variable; an address (WaitOnAddress); a pipe of messages;
// beside them, threads that sleep a millisecond at a time, as games' do.
// Says for each kind how many rounds a second a pair did, the slowest round,
// and how many took longer than 250 ms: a wake-up that got lost. (The first
// 5 seconds, when its code is new, don't count. FILE: said there, wakes.txt)
#define _WIN32_WINNT 0x0602
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>

enum { EVENTS, LIMITED, CONDITION, ADDRESS, PIPE, KINDS };
static const char *names[KINDS] = { "events", "events with a limit", "condition variable", "address", "pipe" };
enum { PAIRS = 3, SLEEPERS = 12 };
struct pair { int kind; HANDLE a, b; CRITICAL_SECTION cs; CONDITION_VARIABLE cv; volatile LONG turn; LONG rounds, lost; double slowest, sum; };
static struct pair pairs[KINDS][PAIRS];
static volatile LONG stop, naps, counts;
static double freq;

static double now(void) { LARGE_INTEGER t; QueryPerformanceCounter(&t); return t.QuadPart * 1000.0 / freq; }

// me: 0 or 1; returns once it's my turn
static void wait_turn(struct pair *p, int me) {
  LONG other = !me;
  char c;
  DWORD n;
  switch (p->kind) {
  case EVENTS: WaitForSingleObject(me ? p->b : p->a, INFINITE); break;
  case LIMITED: while (WaitForSingleObject(me ? p->b : p->a, 5000) == WAIT_TIMEOUT && !stop) { } break;
  case CONDITION:
    EnterCriticalSection(&p->cs);
    while (p->turn != me && !stop) SleepConditionVariableCS(&p->cv, &p->cs, 2000);
    LeaveCriticalSection(&p->cs);
    break;
  case ADDRESS: while (p->turn != me && !stop) WaitOnAddress(&p->turn, &other, sizeof other, 2000); break;
  case PIPE: ReadFile(me ? p->b : p->a, &c, 1, &n, NULL); break;
  }
}
static void give_turn(struct pair *p, int me) {
  DWORD n;
  switch (p->kind) {
  case EVENTS: case LIMITED: SetEvent(me ? p->a : p->b); break;
  case CONDITION: EnterCriticalSection(&p->cs); p->turn = !me; LeaveCriticalSection(&p->cs); WakeConditionVariable(&p->cv); break;
  case ADDRESS: InterlockedExchange(&p->turn, !me); WakeByAddressSingle((void *)&p->turn); break;
  case PIPE: WriteFile(me ? p->b : p->a, "x", 1, &n, NULL); break;
  }
}
static DWORD WINAPI ping(void *arg) {
  struct pair *p = arg;
  while (!stop) {
    double t = now(), d;
    give_turn(p, 0);
    wait_turn(p, 0);
    d = now() - t;
    if (!counts) continue;
    p->rounds++;
    p->sum += d;
    if (d > p->slowest) p->slowest = d;
    if (d > 250) p->lost++;
  }
  give_turn(p, 0);
  return 0;
}
static DWORD WINAPI pong(void *arg) {
  struct pair *p = arg;
  while (!stop) { wait_turn(p, 1); give_turn(p, 1); }
  return 0;
}
static DWORD WINAPI sleeper(void *arg) { (void)arg; while (!stop) { Sleep(1); if (counts) InterlockedIncrement(&naps); } return 0; }

int main(int argc, char **argv) {
  int seconds = argc > 1 ? atoi(argv[1]) : 12, bad = 0;
  LARGE_INTEGER f;
  QueryPerformanceFrequency(&f);
  freq = (double)f.QuadPart;
  for (int k = 0; k < KINDS; k++) for (int i = 0; i < PAIRS; i++) {
    struct pair *p = &pairs[k][i];
    p->kind = k;
    InitializeCriticalSection(&p->cs);
    InitializeConditionVariable(&p->cv);
    if (k == EVENTS || k == LIMITED) { p->a = CreateEventA(NULL, FALSE, FALSE, NULL); p->b = CreateEventA(NULL, FALSE, FALSE, NULL); }
    if (k == PIPE) {
      char name[64];
      snprintf(name, sizeof name, "\\\\.\\pipe\\wakes-%d-%lu", i, GetCurrentProcessId());
      p->a = CreateNamedPipeA(name, PIPE_ACCESS_DUPLEX, PIPE_TYPE_BYTE | PIPE_WAIT, 1, 4096, 4096, 0, NULL);
      p->b = CreateFileA(name, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
      if (p->a == INVALID_HANDLE_VALUE || p->b == INVALID_HANDLE_VALUE) { printf("no pipe: %lu\n", GetLastError()); return 2; }
    }
    CloseHandle(CreateThread(NULL, 0, pong, p, 0, NULL));
    CloseHandle(CreateThread(NULL, 0, ping, p, 0, NULL));
  }
  for (int i = 0; i < SLEEPERS; i++) CloseHandle(CreateThread(NULL, 0, sleeper, NULL, 0, NULL));
  Sleep(5000);
  counts = 1;
  for (int s = 0; s < seconds; s++) Sleep(1000);
  freopen(argc > 2 ? argv[2] : "wakes.txt", "w", stdout);
  for (int k = 0; k < KINDS; k++) {
    LONG rounds = 0, lost = 0, idle = 0;
    double slowest = 0, sum = 0;
    for (int i = 0; i < PAIRS; i++) { struct pair *p = &pairs[k][i]; rounds += p->rounds; lost += p->lost; sum += p->sum; if (p->slowest > slowest) slowest = p->slowest; if (p->rounds < 10) idle++; }
    printf("%-20s %7ld rounds a second a pair, %6.2f ms each, slowest %6.1f ms, over 250 ms: %ld%s\n", names[k], rounds / PAIRS / seconds, rounds ? sum / rounds : 0.0, slowest, lost, idle ? "  A PAIR STANDS STILL" : "");
    bad += lost || idle;
  }
  printf("Sleep(1): %.2f ms\n%s\n", seconds * 1000.0 * SLEEPERS / (naps ? naps : 1), bad ? "FAILED" : "all wake-ups arrived");
  fflush(stdout);
  stop = 1;
  ExitProcess(bad ? 1 : 0);
}
