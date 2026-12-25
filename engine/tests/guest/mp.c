// Message passing between two threads the way x86 lock-free code does it:
// data written, then an index published with a release store (a plain mov
// on x86), read with an acquire load (a plain mov) before the data. On x86
// that's ordered (TSO); translated to a weakly ordered CPU without TSO
// emulation, the consumer can read a slot's old contents. DXMT's command
// chunk ring (ready_for_encode) hands chunks over like this. PASS/FAIL.
#include <pthread.h>
#include <stdio.h>
#include <stdint.h>

#define N 64
#define MSGS 4000000
static uint64_t ring[N][4];
static uint64_t head, tail; // producer's, consumer's
static volatile int stale;

static void *producer(void *arg) {
  (void)arg;
  for (uint64_t i = 1; i <= MSGS; i++) {
    while (i - __atomic_load_n(&tail, __ATOMIC_ACQUIRE) > N) ;
    uint64_t *s = ring[i % N];
    s[0] = i; s[1] = i * 3; s[2] = i * 5; s[3] = i * 7;
    __atomic_store_n(&head, i, __ATOMIC_RELEASE);
  }
  return 0;
}
static void *consumer(void *arg) {
  (void)arg;
  for (uint64_t i = 1; i <= MSGS; i++) {
    while (__atomic_load_n(&head, __ATOMIC_ACQUIRE) < i) ;
    uint64_t *s = ring[i % N];
    if (s[0] != i || s[1] != i * 3 || s[2] != i * 5 || s[3] != i * 7) {
      if (stale++ < 5) printf("message %llu: slot holds %llu %llu %llu %llu\n", (unsigned long long)i,
        (unsigned long long)s[0], (unsigned long long)s[1], (unsigned long long)s[2], (unsigned long long)s[3]);
    }
    __atomic_store_n(&tail, i, __ATOMIC_RELEASE);
  }
  return 0;
}
int main(void) {
  pthread_t p, c;
  pthread_create(&c, 0, consumer, 0);
  pthread_create(&p, 0, producer, 0);
  pthread_join(p, 0);
  pthread_join(c, 0);
  printf("%s: %d stale reads in %d messages\n", stale ? "FAIL" : "PASS", stale, MSGS);
  return stale != 0;
}
