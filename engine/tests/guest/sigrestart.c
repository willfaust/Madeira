#include <signal.h>
#include <stdio.h>
#include <pthread.h>
#include <unistd.h>
#include <string.h>
static volatile int got;
static void h(int s, siginfo_t *si, void *uc) { got++; }
static int fd[2];
static void *thr(void *a) {
  char c = 0;
  ssize_t r = read(fd[0], &c, 1); /* interrupted by signals, restarted, then gets data */
  printf("thread read returned %zd c=%c got=%d\n", r, c, got);
  return 0;
}
int main(void) {
  struct sigaction sa; memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = h; sa.sa_flags = SA_SIGINFO | SA_RESTART;
  sigaction(SIGUSR1, &sa, 0);
  pipe(fd);
  pthread_t t; pthread_create(&t, 0, thr, 0);
  usleep(100000);
  pthread_kill(t, SIGUSR1);
  usleep(100000);
  pthread_kill(t, SIGUSR1);
  usleep(100000);
  write(fd[1], "x", 1);
  pthread_join(t, 0);
  printf("done got=%d\n", got);
  return 0;
}
