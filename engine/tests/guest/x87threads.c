// x87 in several threads at once (each thread's CPU state is in its own
// Sys area): long double sums, products and square roots with exact
// answers, each thread its own, checked. With paging, FEX takes the x87
// slow path (indexed context accesses); those have to use the thread's
// base. PASS/FAIL.
#include <pthread.h>
#include <stdio.h>
#include <math.h>

static volatile int fails;

static void *worker(void *arg) {
  const long k = (long)arg;
  for (int round = 0; round < 2000; round++) {
    long double s = 0, p = 1;
    for (long i = 1; i <= 64; i++) s += (long double)(i * k) * 0.5L;
    for (long i = 1; i <= 8; i++) p *= (long double)(k + i);
    long double r = sqrtl((long double)(4 * k * k * (round + 1) * (round + 1)));
    const long double want_s = 0.5L * k * 64 * 65 / 2;
    long double want_p = 1;
    for (long i = 1; i <= 8; i++) want_p *= (long double)(k + i);
    if (s != want_s || p != want_p || r != (long double)(2 * k * (round + 1))) {
      if (fails++ < 5) printf("FAIL: thread %ld round %d: s %Lf (%Lf) p %Lf (%Lf) r %Lf\n", k, round, s, want_s, p, want_p, r);
      return 0;
    }
  }
  return 0;
}

int main(void) {
  pthread_t th[4];
  for (long i = 0; i < 4; i++) pthread_create(&th[i], 0, worker, (void *)(i * 7 + 3));
  for (int i = 0; i < 4; i++) pthread_join(th[i], 0);
  printf(fails ? "FAIL\n" : "PASS\n");
  return fails != 0;
}
