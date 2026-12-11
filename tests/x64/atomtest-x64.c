/* atomtest-x64: the x86-64 atomics a lock-free queue is built on, under FEX.
 *
 * 64-bit Steam's job and message queues (tier0_s64 TSQueue) are lock-free on
 * CMPXCHG16B; the 32-bit client's use CMPXCHG8B. 64-bit Steam receives its
 * server-list reply and the waiting job is never resumed while every thread
 * idles -- what one lost queue entry looks like. This checks CMPXCHG16B's
 * semantics on one thread, then stresses a tagged-pointer lock-free stack on
 * it from several threads and counts every node, so a lost or duplicated push
 * shows up as a number. Windows' own SList and unaligned LOCK operations are
 * cross-checks. Output: atomtest-result.txt in the current directory.
 *
 * Build: x86_64-w64-mingw32-clang -O2 -mcx16 atomtest-x64.c -o atomtest-x64.exe */
#include <windows.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <intrin.h>

/* MSVC's _InterlockedCompareExchange128, which mingw's C headers do not
 * declare: LOCK CMPXCHG16B; 1 = swapped, 0 = comparand reloaded from memory. */
static unsigned char cas16( volatile LONG64 *dst, LONG64 hi, LONG64 lo, LONG64 *cmp )
{
    unsigned char r;
    __asm__ __volatile__( "lock cmpxchg16b %1\n\tsetz %0"
                          : "=q"(r), "+m"(*(volatile __int128 *)dst), "+a"(cmp[0]), "+d"(cmp[1])
                          : "b"(lo), "c"(hi) : "memory", "cc" );
    return r;
}

static FILE *out;
static int failures;

#define CHECK(cond, ...) do { if (!(cond)) { failures++; fprintf( out, "FAIL " __VA_ARGS__ ); fprintf( out, "\n" ); } } while (0)

/* ---- 1. CMPXCHG16B semantics, single thread ------------------------------ */
static void test_cas16_semantics(void)
{
    __attribute__((aligned(16))) volatile LONG64 mem[2];
    __attribute__((aligned(16))) LONG64 cmp[2];
    unsigned char r;
    int i;

    for (i = 0; i < 1000; i++)
    {
        LONG64 lo = 0x1111111111111111ll * (i & 15) + i, hi = 0x2222222222222222ll ^ ((LONG64)i << 20);
        mem[0] = lo; mem[1] = hi;

        /* success: memory replaced, returns 1 */
        cmp[0] = lo; cmp[1] = hi;
        r = cas16( mem, hi + 1, lo + 1, cmp );
        CHECK( r == 1 && mem[0] == lo + 1 && mem[1] == hi + 1, "cas16 success i=%d r=%d mem=%llx:%llx", i, r,
               (unsigned long long)mem[1], (unsigned long long)mem[0] );

        /* failure on the low half: memory unchanged, comparand reloaded, returns 0 */
        cmp[0] = lo; cmp[1] = hi + 1;
        r = cas16( mem, 7, 9, cmp );
        CHECK( r == 0 && mem[0] == lo + 1 && mem[1] == hi + 1 && cmp[0] == lo + 1 && cmp[1] == hi + 1,
               "cas16 fail-low i=%d r=%d mem=%llx:%llx cmp=%llx:%llx", i, r, (unsigned long long)mem[1],
               (unsigned long long)mem[0], (unsigned long long)cmp[1], (unsigned long long)cmp[0] );

        /* failure on the high half only */
        cmp[0] = lo + 1; cmp[1] = hi;
        r = cas16( mem, 7, 9, cmp );
        CHECK( r == 0 && mem[0] == lo + 1 && mem[1] == hi + 1 && cmp[0] == lo + 1 && cmp[1] == hi + 1,
               "cas16 fail-high i=%d r=%d mem=%llx:%llx cmp=%llx:%llx", i, r, (unsigned long long)mem[1],
               (unsigned long long)mem[0], (unsigned long long)cmp[1], (unsigned long long)cmp[0] );
    }
    fprintf( out, "cas16 semantics: done\n" );
}

/* ---- 2. lock-free stack on CMPXCHG16B, several threads ------------------- */
typedef struct node { struct node *next; LONG64 id; } node;
static __attribute__((aligned(16))) volatile LONG64 top[2];   /* [0] = pointer, [1] = ABA tag */

static void push( node *n )
{
    __attribute__((aligned(16))) LONG64 old[2];
    do
    {
        old[0] = top[0]; old[1] = top[1];
        n->next = (node *)old[0];
    } while (!cas16( top, old[1] + 1, (LONG64)n, old ));
}

static node *pop(void)
{
    __attribute__((aligned(16))) LONG64 old[2];
    node *n;
    do
    {
        old[0] = top[0]; old[1] = top[1];
        n = (node *)old[0];
        if (!n) return NULL;
    } while (!cas16( top, old[1] + 1, (LONG64)n->next, old ));
    return n;
}

#define NTHREADS 6
#define NODES_PER_THREAD 4096
#define ROUNDS 200
static node pool[NTHREADS * NODES_PER_THREAD];

static DWORD WINAPI stack_worker( void *arg )
{
    int t = (int)(INT_PTR)arg, r, i;
    node *mine[64];
    for (r = 0; r < ROUNDS; r++)
    {
        /* take up to 64 nodes, then give them all back */
        int got = 0;
        for (i = 0; i < 64; i++) { node *n = pop(); if (!n) break; mine[got++] = n; }
        for (i = 0; i < got; i++) push( mine[i] );
    }
    (void)t;
    return 0;
}

static void test_cas16_stack(void)
{
    HANDLE th[NTHREADS];
    static unsigned char seen[NTHREADS * NODES_PER_THREAD];
    int i, count = 0, dup = 0;
    node *n;
    DWORD t0 = GetTickCount();

    top[0] = 0; top[1] = 0;
    for (i = 0; i < NTHREADS * NODES_PER_THREAD; i++) { pool[i].id = i; push( &pool[i] ); }
    for (i = 0; i < NTHREADS; i++) th[i] = CreateThread( NULL, 0, stack_worker, (void *)(INT_PTR)i, 0, NULL );
    WaitForMultipleObjects( NTHREADS, th, TRUE, 120000 );
    for (i = 0; i < NTHREADS; i++) CloseHandle( th[i] );

    memset( seen, 0, sizeof(seen) );
    while ((n = pop()) && count < NTHREADS * NODES_PER_THREAD + 10)
    {
        if (n->id < 0 || n->id >= NTHREADS * NODES_PER_THREAD) { dup++; continue; }
        if (seen[n->id]++) dup++;
        count++;
    }
    CHECK( count == NTHREADS * NODES_PER_THREAD && !dup, "cas16 stack: %d of %d nodes back, %d duplicate/bad",
           count, NTHREADS * NODES_PER_THREAD, dup );
    fprintf( out, "cas16 stack: %d of %d nodes back, %d duplicate/bad, tag=%lld, %lu ms\n", count,
             NTHREADS * NODES_PER_THREAD, dup, (long long)top[1], GetTickCount() - t0 );
}

/* ---- 3. Windows SList (ntdll's own, not FEX's), several threads ---------- */
typedef struct { SLIST_ENTRY e; LONG id; } snode;
static SLIST_HEADER slist;
static snode spool[NTHREADS * NODES_PER_THREAD];

static DWORD WINAPI slist_worker( void *arg )
{
    int r, i;
    SLIST_ENTRY *mine[64];
    (void)arg;
    for (r = 0; r < ROUNDS; r++)
    {
        int got = 0;
        for (i = 0; i < 64; i++) { SLIST_ENTRY *e = InterlockedPopEntrySList( &slist ); if (!e) break; mine[got++] = e; }
        for (i = 0; i < got; i++) InterlockedPushEntrySList( &slist, mine[i] );
    }
    return 0;
}

static void test_slist(void)
{
    HANDLE th[NTHREADS];
    int i, count = 0;
    InitializeSListHead( &slist );
    for (i = 0; i < NTHREADS * NODES_PER_THREAD; i++) { spool[i].id = i; InterlockedPushEntrySList( &slist, &spool[i].e ); }
    for (i = 0; i < NTHREADS; i++) th[i] = CreateThread( NULL, 0, slist_worker, NULL, 0, NULL );
    WaitForMultipleObjects( NTHREADS, th, TRUE, 120000 );
    for (i = 0; i < NTHREADS; i++) CloseHandle( th[i] );
    while (InterlockedPopEntrySList( &slist ) && count < NTHREADS * NODES_PER_THREAD + 10) count++;
    CHECK( count == NTHREADS * NODES_PER_THREAD, "slist: %d of %d entries back", count, NTHREADS * NODES_PER_THREAD );
    fprintf( out, "slist: %d of %d entries back\n", count, NTHREADS * NODES_PER_THREAD );
}

/* ---- 4. LOCK ops on unaligned (cache-line-split) addresses, several threads */
static __attribute__((aligned(64))) volatile unsigned char splitbuf[256];
#define SPLIT_ITERS 100000

static DWORD WINAPI split_worker( void *arg )
{
    volatile LONG *p32 = (volatile LONG *)(splitbuf + 62);         /* straddles 64 */
    volatile LONG64 *p64 = (volatile LONG64 *)(splitbuf + 128 + 60);
    int i;
    (void)arg;
    for (i = 0; i < SPLIT_ITERS; i++)
    {
        _InterlockedExchangeAdd( p32, 1 );
        _InterlockedExchangeAdd64( p64, 1 );
    }
    return 0;
}

static void test_split_locks(void)
{
    HANDLE th[4];
    int i;
    memset( (void *)splitbuf, 0, sizeof(splitbuf) );
    for (i = 0; i < 4; i++) th[i] = CreateThread( NULL, 0, split_worker, NULL, 0, NULL );
    WaitForMultipleObjects( 4, th, TRUE, 120000 );
    for (i = 0; i < 4; i++) CloseHandle( th[i] );
    {
        LONG v32 = *(volatile LONG *)(splitbuf + 62);
        LONG64 v64 = *(volatile LONG64 *)(splitbuf + 128 + 60);
        CHECK( v32 == 4 * SPLIT_ITERS && v64 == 4 * SPLIT_ITERS, "split lock xadd: 32-bit %ld, 64-bit %lld, want %d",
               (long)v32, (long long)v64, 4 * SPLIT_ITERS );
        fprintf( out, "split lock xadd: 32-bit %ld, 64-bit %lld, want %d\n", (long)v32, (long long)v64, 4 * SPLIT_ITERS );
    }
}

int main(void)
{
    out = fopen( "atomtest-result.txt", "w" );
    if (!out) out = stdout;
    test_cas16_semantics();
    test_cas16_stack();
    test_slist();
    test_split_locks();
    fprintf( out, "SUMMARY failures=%d\n", failures );
    printf( "[atomtest] failures=%d (details in atomtest-result.txt)\n", failures );
    if (out != stdout) fclose( out );
    return failures ? 1 : 0;
}
