#include <signal.h>
#include <stdio.h>
#include <pthread.h>
#include <unistd.h>
#include <string.h>
static volatile int got, gotinfo;
static void h(int s, siginfo_t *si, void *uc) { got = s; gotinfo = si->si_signo; }
static void *thr(void *a) {
  /* blocked in read on a pipe until a signal interrupts it (SA_RESTART off) */
  int *fd = a; char c;
  ssize_t r = read(fd[0], &c, 1);
  printf("thread read returned %zd (%s), got=%d\n", r, r < 0 ? "EINTR expected" : "?", got);
  return 0;
}
int main(void) {
  struct sigaction sa; memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = h; sa.sa_flags = SA_SIGINFO;
  sigaction(SIGUSR1, &sa, 0);
  raise(SIGUSR1);
  printf("raise: got=%d info=%d\n", got, gotinfo);
  got = 0;
  int fd[2]; pipe(fd);
  pthread_t t; pthread_create(&t, 0, thr, fd);
  usleep(200000);
  pthread_kill(t, SIGUSR1);
  pthread_join(t, 0);
  double x = 1.5; for (int i = 0; i < 3; i++) { raise(SIGUSR1); x *= 2; }
  printf("after handlers x=%g got=%d\n", x, got);
  return 0;
}
