#include <stdio.h>
#include <pthread.h>
static void *thr(void *a) { printf("thread %ld\n", (long)a); return 0; }
int main(int argc, char **argv) { pthread_t t; pthread_create(&t, 0, thr, (void *)42); pthread_join(t, 0); printf("hello from x86-64 musl, argc=%d\n", argc); return 0; }
