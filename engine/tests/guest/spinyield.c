// spinyield: one thread spins (clock_gettime + sched_yield, as UE4's waits
// do) until another sets a flag 200 ms in: how long it took and how many
// rounds (thread_core.js sched_yield backoff: a few thousand, not millions)
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>
static volatile int flag;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static void *setter(void *a) { (void)a; usleep(200000); flag = 1; return 0; }
int main(void) {
  pthread_t t;
  double t0 = now();
  pthread_create(&t, 0, setter, 0);
  long rounds = 0;
  while (!flag) { now(); now(); sched_yield(); rounds++; }
  double ms = now() - t0;
  pthread_join(t, 0);
  printf("spinyield: flag seen after %.1f ms, %ld rounds\n", ms, rounds);
  return ms > 1000;
}
