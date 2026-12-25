// ntstress: /dev/ntsync hammered by several threads: nothing lost, nothing taken twice, no wake-up missed (a hang: the alarm)
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <sched.h>
#include <stdatomic.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>
struct sem_args { uint32_t count, max; }; struct mutex_args { uint32_t owner, count; }; struct event_args { uint32_t manual, signaled; };
struct wait_args { uint64_t timeout, objs; uint32_t count, index, flags, owner, alert, pad; };
#define CREATE_SEM _IOW('N', 0x80, struct sem_args)
#define SEM_RELEASE _IOWR('N', 0x81, uint32_t)
#define WAIT_ANY _IOWR('N', 0x82, struct wait_args)
#define WAIT_ALL _IOWR('N', 0x83, struct wait_args)
#define CREATE_MUTEX _IOW('N', 0x84, struct mutex_args)
#define MUTEX_UNLOCK _IOWR('N', 0x85, struct mutex_args)
#define CREATE_EVENT _IOW('N', 0x87, struct event_args)
#define EVENT_SET _IOR('N', 0x88, uint32_t)
#define EVENT_RESET _IOR('N', 0x89, uint32_t)
static int dev; static _Atomic int bad;
static uint64_t now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000000000ull + t.tv_nsec; }
static int waitn(unsigned long how, int *o, int n, uint32_t owner, uint64_t timeout, uint32_t *idx) {
  struct wait_args a = { timeout, (uint64_t)(uintptr_t)o, n, 0, 0, owner, 0, 0 };
  int r = ioctl(dev, how, &a); if (idx) *idx = a.index; return r < 0 ? -errno : r; }
static int sem(int c, int m) { struct sem_args a = { c, m }; return ioctl(dev, CREATE_SEM, &a); }
static int event(int man, int s) { struct event_args a = { man, s }; return ioctl(dev, CREATE_EVENT, &a); }
static int mutex(void) { struct mutex_args a = { 0, 0 }; return ioctl(dev, CREATE_MUTEX, &a); }
static void set(int e) { uint32_t p; if (ioctl(e, EVENT_SET, &p)) bad++; }
static void rel(int s, uint32_t n) { if (ioctl(s, SEM_RELEASE, &n)) bad++; }
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL: " __VA_ARGS__); printf("\n"); bad++; } } while (0)
static int ROUNDS = 20000;
// 1. two threads, two auto-reset events, in turn
static int ea, eb; static long turns;
static void *pong(void *u) { for (int i = 0; i < ROUNDS; i++) { if (waitn(WAIT_ANY, &ea, 1, 7, ~0ull, 0)) bad++; turns++; set(eb); } return 0; }
// 2. a semaphore: what's released is what's taken, by several, some with short timeouts
static int s1; static _Atomic long taken, done;
static void *eat(void *u) { long id = (long)u; for (;;) { int r = waitn(WAIT_ANY, &s1, 1, 100 + id, id & 1 ? ~0ull : now() + 200000, 0); if (r == 0) { if (atomic_fetch_add(&taken, 1) + 1 > 3l * ROUNDS) break; } else if (r != -ETIMEDOUT) { bad++; break; } if (atomic_load(&done)) break; } return 0; }
static void *feed(void *u) { for (int i = 0; i < ROUNDS; i++) rel(s1, 1 + (i % 2) * 0); return 0; }
// 3. a mutex round a plain counter
static int m1; static volatile long plain;
static void *lock(void *u) { uint32_t me = 200 + (uint32_t)(long)u; for (int i = 0; i < ROUNDS / 2; i++) { if (waitn(WAIT_ANY, &m1, 1, me, ~0ull, 0)) bad++; long v = plain; if (i % 64 == 0) sched_yield(); plain = v + 1; struct mutex_args a = { me, 0 }; if (ioctl(m1, MUTEX_UNLOCK, &a) || a.count != 1) bad++; } return 0; }
// 4. wait-any on three auto events set by two threads: each set taken once (the setter waits for its echo)
static int e3[3], echo[2]; static _Atomic long got3; static _Atomic int over;
static void *setter(void *u) { long id = (long)u; for (int i = 0; i < ROUNDS / 2; i++) { set(e3[id]); if (waitn(WAIT_ANY, &echo[id], 1, 300 + id, ~0ull, 0)) bad++; } return 0; }
static void *any(void *u) { for (;;) { uint32_t i = 9; if (waitn(WAIT_ANY, e3, 3, 310, ~0ull, &i)) { bad++; return 0; } if (i == 2) return 0; got3++; set(echo[i]); } }
// 5. wait-all: a mutex and a semaphore together, against single takers
static int all[2]; static _Atomic long alltook; static volatile long plain2;
static void *allw(void *u) { uint32_t me = 400 + (uint32_t)(long)u; for (int i = 0; i < ROUNDS / 8; i++) { if (waitn(WAIT_ALL, all, 2, me, ~0ull, 0)) bad++; long v = plain2; plain2 = v + 1; struct mutex_args a = { me, 0 }; if (ioctl(all[0], MUTEX_UNLOCK, &a)) bad++; rel(all[1], 1); alltook++; } return 0; }
int main(int c, char **v) {
  if (c > 1) ROUNDS = atoi(v[1]); setvbuf(stdout, 0, _IONBF, 0); dev = open("/dev/ntsync", O_RDWR); if (dev < 0) return 2; alarm(100);
  pthread_t t[8]; uint64_t t0 = now();
  ea = event(0, 0); eb = event(0, 0); pthread_create(&t[0], 0, pong, 0);
  for (int i = 0; i < ROUNDS; i++) { set(ea); if (waitn(WAIT_ANY, &eb, 1, 8, ~0ull, 0)) bad++; } pthread_join(t[0], 0);
  CHECK(turns == ROUNDS, "turns %ld", turns); printf("turns: %d, %.1f us each\n", ROUNDS, (now() - t0) / 1000.0 / ROUNDS); t0 = now();
  s1 = sem(0, 1 << 30); for (long i = 0; i < 4; i++) pthread_create(&t[i], 0, eat, (void *)i); for (long i = 0; i < 3; i++) pthread_create(&t[4 + i], 0, feed, 0);
  for (int i = 4; i < 7; i++) pthread_join(t[i], 0); while (atomic_load(&taken) < 3l * ROUNDS) usleep(500); done = 1; rel(s1, 4); for (int i = 0; i < 4; i++) pthread_join(t[i], 0);
  printf("semaphore: %ld released, taken %ld, %.1f ms\n", 3l * ROUNDS, (long)taken, (now() - t0) / 1e6); t0 = now();
  m1 = mutex(); for (long i = 0; i < 4; i++) pthread_create(&t[i], 0, lock, (void *)i); for (int i = 0; i < 4; i++) pthread_join(t[i], 0);
  CHECK(plain == 4l * (ROUNDS / 2), "mutex: %ld of %ld", plain, 4l * (ROUNDS / 2)); printf("mutex: %ld, %.1f ms\n", plain, (now() - t0) / 1e6); t0 = now();
  for (int i = 0; i < 3; i++) e3[i] = event(0, 0); for (int i = 0; i < 2; i++) echo[i] = event(0, 0); pthread_create(&t[0], 0, any, 0); for (long i = 0; i < 2; i++) pthread_create(&t[1 + i], 0, setter, (void *)i);
  for (int i = 1; i < 3; i++) pthread_join(t[i], 0); set(e3[2]); pthread_join(t[0], 0); CHECK(got3 == 2l * (ROUNDS / 2), "any: %ld", (long)got3); printf("any: %ld, %.1f ms\n", (long)got3, (now() - t0) / 1e6); t0 = now();
  all[0] = mutex(); all[1] = sem(1, 10); for (long i = 0; i < 4; i++) pthread_create(&t[i], 0, allw, (void *)i); for (int i = 0; i < 4; i++) pthread_join(t[i], 0);
  CHECK(plain2 == 4l * (ROUNDS / 8) && alltook == plain2, "all: %ld of %d", plain2, 4 * (ROUNDS / 8)); printf("all: %ld, %.1f ms\n", plain2, (now() - t0) / 1e6);
  uint64_t a = now(); int r = waitn(WAIT_ANY, &ea, 1, 8, now() + 5000000, 0); CHECK(r == -ETIMEDOUT && now() - a > 4000000, "timeout: %d", r); r = waitn(WAIT_ANY, &ea, 1, 8, 0, 0); CHECK(r == -ETIMEDOUT, "poll: %d", r);
  printf(bad ? "ntstress: %d WRONG\n" : "ntstress: all ok\n", (int)bad); return bad != 0;
}
