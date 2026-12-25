// Paged guest memory under pressure: rings of 64-byte nodes scattered over
// big anonymous memory (above 4 GB with paging), each {next, prev, id, sum},
// walked and checked by several threads, each ring rebuilt and rewired as it
// goes. With a small frame pool nearly every step pages. A node whose
// pointers or checksum are wrong is a page with the wrong bytes.
//   pagedchase [MB] [threads] [seconds]   (defaults 256 4 20)
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>

struct node { struct node *next, *prev; uint64_t id, sum; uint64_t pad[4]; };
static uint8_t *mem;
static size_t nnodes;
static int seconds;
static volatile int failed;

static uint64_t mix(uint64_t x) { x ^= x >> 33; x *= 0xff51afd7ed558ccdull; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ull; return x ^ (x >> 33); }
static uint64_t sumof(struct node *n) { return mix((uint64_t)(uintptr_t)n->next ^ ((uint64_t)(uintptr_t)n->prev << 1) ^ n->id); }

static void *worker(void *arg) {
  const int id = (int)(intptr_t)arg, nt = (int)(intptr_t)0;
  (void)nt;
  const size_t per = nnodes / 64; // (nodes per ring)
  uint64_t seed = 0x1234567 + id * 7919, rounds = 0, steps = 0;
  time_t end = time(NULL) + seconds;
  while (time(NULL) < end && !failed) {
    // a ring over random nodes from this thread's share (node i: i % 4 == id)
    struct node *first = NULL, *prev = NULL;
    const size_t N = nnodes / 4; // (a power of two: an odd stride visits distinct nodes)
    seed = mix(seed + rounds);
    const size_t start = seed % N, stride = (mix(seed) % N) | 1;
    for (size_t k = 0; k < per; k++) {
      size_t i = ((start + k * stride) % N) * 4 + (size_t)id;
      struct node *n = (struct node *)(mem + i * sizeof(struct node));
      n->id = (rounds << 32) | k;
      n->prev = prev;
      if (prev) prev->next = n; else first = n;
      prev = n;
    }
    prev->next = first;
    first->prev = prev;
    for (struct node *n = first;; n = n->next) { n->sum = sumof(n); if (n->next == first) break; }
    // walk it twice, both ways, checking
    for (int pass = 0; pass < 2 && !failed; pass++) {
      size_t k = 0;
      for (struct node *n = first;; n = pass ? n->prev : n->next, k++) {
        steps++;
        if (n->sum != sumof(n) || (n->next->prev != n) || (n->prev->next != n)) {
          printf("FAIL: thread %d round %llu pass %d step %zu: node %p next %p prev %p id %llx sum %llx (want %llx)\n", id,
                 (unsigned long long)rounds, pass, k, (void *)n, (void *)n->next, (void *)n->prev, (unsigned long long)n->id,
                 (unsigned long long)n->sum, (unsigned long long)sumof(n));
          failed = 1;
          break;
        }
        if (k > per + 1) { printf("FAIL: thread %d: ring too long\n", id); failed = 1; break; }
        if ((pass ? n->prev : n->next) == first) break;
      }
    }
    rounds++;
  }
  printf("thread %d: %llu rounds, %llu steps\n", id, (unsigned long long)rounds, (unsigned long long)steps);
  return NULL;
}

int main(int argc, char **argv) {
  size_t mb = argc > 1 ? strtoul(argv[1], 0, 10) : 256;
  int threads = argc > 2 ? atoi(argv[2]) : 4;
  seconds = argc > 3 ? atoi(argv[3]) : 20;
  if (threads > 4) threads = 4;
  mem = mmap(NULL, mb << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (mem == MAP_FAILED) { printf("mmap failed\n"); return 1; }
  nnodes = (mb << 20) / sizeof(struct node);
  printf("%zu MB at %p, %zu nodes, %d threads, %d s\n", mb, (void *)mem, nnodes, threads, seconds);
  pthread_t th[4];
  for (int i = 0; i < threads; i++) pthread_create(&th[i], NULL, worker, (void *)(intptr_t)i);
  for (int i = 0; i < threads; i++) pthread_join(th[i], NULL);
  printf(failed ? "FAIL\n" : "PASS\n");
  return failed;
}
