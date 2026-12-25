// cmpxchg16b from several threads at once: a lock-free stack of nodes with
// a {pointer, count} head (as Windows SLISTs and Wine's LFH heap groups use
// it). A node popped twice (the 16-byte CAS not atomic) is caught: each
// pop claims its node with an atomic exchange. PASS/FAIL.
#include <pthread.h>
#include <stdio.h>
#include <stdint.h>

#define NODES 64
#define THREADS 8
#define ROUNDS 200000

struct node { struct node *next; int owned; };
static struct node nodes[NODES];
typedef unsigned __int128 u128;
static u128 head __attribute__((aligned(16)));
static volatile int fails, pops;

static u128 pack(struct node *n, uint64_t c) { return (u128)c << 64 | (uintptr_t)n; }

static void push(struct node *n) {
  u128 old = __atomic_load_n(&head, __ATOMIC_RELAXED), nw;
  do {
    n->next = (struct node *)(uintptr_t)old;
    nw = pack(n, (uint64_t)(old >> 64) + 1);
  } while (!__atomic_compare_exchange_n(&head, &old, nw, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST));
}
static struct node *pop(void) {
  u128 old = __atomic_load_n(&head, __ATOMIC_RELAXED), nw;
  struct node *n;
  do {
    n = (struct node *)(uintptr_t)old;
    if (!n) return 0;
    nw = pack(n->next, (uint64_t)(old >> 64) + 1);
  } while (!__atomic_compare_exchange_n(&head, &old, nw, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST));
  return n;
}

static void *worker(void *arg) {
  (void)arg;
  for (int r = 0; r < ROUNDS; r++) {
    struct node *n = pop();
    if (!n) continue;
    if (__atomic_exchange_n(&n->owned, 1, __ATOMIC_SEQ_CST)) {
      if (__atomic_fetch_add(&fails, 1, __ATOMIC_SEQ_CST) < 5) printf("node %d popped twice (round %d)\n", (int)(n - nodes), r);
      continue; // (leave it: it's someone else's)
    }
    __atomic_fetch_add(&pops, 1, __ATOMIC_RELAXED);
    __atomic_store_n(&n->owned, 0, __ATOMIC_SEQ_CST);
    push(n);
  }
  return 0;
}

int main(void) {
  for (int i = 0; i < NODES; i++) push(&nodes[i]);
  pthread_t t[THREADS];
  for (long i = 0; i < THREADS; i++) pthread_create(&t[i], 0, worker, (void *)i);
  for (int i = 0; i < THREADS; i++) pthread_join(t[i], 0);
  int left = 0;
  for (struct node *n = (struct node *)(uintptr_t)head; n && left <= NODES; n = n->next) left++;
  if (left != NODES && fails < 5) printf("stack has %d nodes, not %d\n", left, NODES);
  printf("%s: %d pops, %d double pops, %d nodes left\n", !fails && left == NODES ? "PASS" : "FAIL", pops, fails, left);
  return fails || left != NODES;
}
