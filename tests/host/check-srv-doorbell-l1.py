#!/usr/bin/env python3
"""L1 summary bitmap for the wineserver request doorbell (build/wineserver/fd_ios.c).

Verifies two properties of the production ios_wineserver_wake /
ios_wineserver_ring / ios_doorbell_service implementation extracted from
build/wineserver/fd_ios.c:

1. Work skipping (deterministic leaf-word probe):
   - an empty pass touches 0 words of ios_srv_bell[] (instead of all 256);
   - ringing 1 thread in group 0 (tid=0x4) or group 63 (tid=0xFFFC) touches
     only its 4-word group (4 loads + 1 exchange = 5 accesses);
   - ringing 2 threads in groups 0 and 63 touches only those 2 groups (10 accesses).

2. Functional and concurrency correctness under ASan+UBSan and TSan:
   - boundary TIDs (0x4, 0xFFFC) and every group boundary 0..63;
   - invalid TIDs (0, 1, 2, 3, 0x10000, 0x10004, 0x40002, 0xFFFFFFFC, 0xFFFFFFFF)
     raise ios_srv_bell_full without setting ios_srv_bell_l1;
   - unconditional L1 update: if a leaf word is already non-zero while its L1 bit
     is still 0 (preempted peer), ringing another TID in the same word still sets
     the L1 bit and delivers both TIDs;
   - partial re-ring across group 0 and group 63 re-arms both leaf and L1 bits;
   - stale L1 bit with empty leaf words drains cleanly without polling any thread;
   - 8-thread contention stress test mixing same-word peers, same-group
     sibling-word peers, and boundary/mid groups (0, 31, 63) with coalesced
     wake, partial reads, and no 1 ms fallback tick delivers every request
     with zero losses and no data races.

Needs python3 and a C compiler with pthreads, ASan/UBSan, and TSan (CC, default cc).
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/wineserver/fd_ios.c').read_text()

wake = src[src.index('static volatile int ios_srv_wake_pending;'):]
wake = wake[:wake.index('\n}\n', wake.index('void ios_wineserver_ring(')) + 3]
service = src[src.index('static unsigned long long ios_bell_threads, ios_bell_again;'):]
service = service[:service.index('\n#endif', service.index('static void ios_doorbell_service(void)'))]

cc = os.environ.get('CC', 'cc')
base_flags = [
    '-O2', '-g', '-pthread', '-std=gnu11', '-Wall', '-Werror',
    '-Wno-unused-function', '-I', str(root / 'build'),
]

# --- 1. Deterministic leaf-word touch probe (no direct reference to ios_srv_bell_l1) ---
probe_harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include "madeira_cfg.h"

typedef int semaphore_t;
typedef unsigned int mach_port_t;
static semaphore_t ios_srv_wake_sem = 0;
#define semaphore_signal(s) ((void)(s))
''' + wake + r'''
static unsigned int seen_tids[16];
static int seen_count;

int ios_doorbell_poll_thread( unsigned int tid )
{
    if (seen_count < 16) seen_tids[seen_count] = tid;
    seen_count++;
    return 0;
}

static volatile unsigned long long *ios_bell_raw(void) { return ios_srv_bell; }
static unsigned long long probe_bell_touches;
static volatile unsigned long long *ios_bell_probe(void)
{
    probe_bell_touches++;
    return ios_bell_raw();
}
#define ios_srv_bell (ios_bell_probe())
''' + service + r'''
#undef ios_srv_bell

static void expect_eq( const char *label, unsigned long long got, unsigned long long want )
{
    if (got != want)
    {
        fprintf( stderr, "FAIL: %s: got %llu, expected %llu\n", label, got, want );
        exit( 1 );
    }
}

int main(void)
{
    /* Empty pass must not touch any of the 256 leaf words. */
    probe_bell_touches = 0;
    seen_count = 0;
    ios_doorbell_service();
    expect_eq( "empty pass leaf touches", probe_bell_touches, 0 );
    expect_eq( "empty pass polled threads", (unsigned long long)seen_count, 0 );

    /* Single thread in group 0 (tid=0x4, word 0): 4 loads in group + 1 exchange = 5. */
    ios_wineserver_ring( 0x4 );
    probe_bell_touches = 0;
    seen_count = 0;
    ios_doorbell_service();
    expect_eq( "group 0 single-thread leaf touches", probe_bell_touches, 5 );
    expect_eq( "group 0 polled count", (unsigned long long)seen_count, 1 );
    expect_eq( "group 0 polled tid", seen_tids[0], 0x4 );

    /* Single thread in group 63 (tid=0xFFFC, word 255): 4 loads in group + 1 exchange = 5. */
    ios_wineserver_ring( 0xFFFC );
    probe_bell_touches = 0;
    seen_count = 0;
    ios_doorbell_service();
    expect_eq( "group 63 single-thread leaf touches", probe_bell_touches, 5 );
    expect_eq( "group 63 polled count", (unsigned long long)seen_count, 1 );
    expect_eq( "group 63 polled tid", seen_tids[0], 0xFFFC );

    /* Two threads in groups 0 and 63: 8 group loads + 2 exchanges = 10. */
    ios_wineserver_ring( 0x4 );
    ios_wineserver_ring( 0xFFFC );
    probe_bell_touches = 0;
    seen_count = 0;
    ios_doorbell_service();
    expect_eq( "two-group leaf touches", probe_bell_touches, 10 );
    expect_eq( "two-group polled count", (unsigned long long)seen_count, 2 );
    expect_eq( "two-group first tid", seen_tids[0], 0x4 );
    expect_eq( "two-group second tid", seen_tids[1], 0xFFFC );

    /* Subsequent empty pass touches 0 leaf words again. */
    probe_bell_touches = 0;
    seen_count = 0;
    ios_doorbell_service();
    expect_eq( "post-drain empty pass leaf touches", probe_bell_touches, 0 );

    printf( "probe ok: empty=0, 1-group=5, 2-group=10 leaf touches (out of 256 words)\n" );
    return 0;
}
'''

# --- 2. Full boundary, invariant, and 8-thread stress harness (ASan+UBSan and TSan) ---
full_harness = r'''
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "madeira_cfg.h"

/* Counted wake primitive for macOS/Linux hosts (macOS has no sem_timedwait). */
typedef struct { pthread_mutex_t lock; pthread_cond_t ready; unsigned count; } sem_t;
static int sem_init( sem_t *s, int shared, unsigned value )
{
    (void)shared;
    s->count = value;
    pthread_mutex_init( &s->lock, NULL );
    return pthread_cond_init( &s->ready, NULL );
}
static int sem_post( sem_t *s )
{
    pthread_mutex_lock( &s->lock );
    s->count++;
    pthread_cond_signal( &s->ready );
    pthread_mutex_unlock( &s->lock );
    return 0;
}
static int sem_timedwait( sem_t *s, const struct timespec *limit )
{
    int result = 0;
    pthread_mutex_lock( &s->lock );
    while (!s->count && !result) result = pthread_cond_timedwait( &s->ready, &s->lock, limit );
    if (!result) s->count--;
    pthread_mutex_unlock( &s->lock );
    errno = result;
    return result ? -1 : 0;
}

typedef int semaphore_t;
typedef unsigned int mach_port_t;
static sem_t real_sem;
static semaphore_t ios_srv_wake_sem = 0;
#define semaphore_signal(s) sem_post(&real_sem)
''' + wake + r'''
enum { MODE_UNIT = 0, MODE_STRESS = 1 };
static int test_mode = MODE_UNIT;

/* Unit-test polling state (single-threaded phase). */
static unsigned int unit_polled[512];
static int unit_polled_n;
static int unit_return_partial[2];
static unsigned int unit_partial_tids[2];

/* Stress-test state: 8 threads mixing same-word peers (w0: 0x0004/0x0008,
 * w255: 0xFF04/0xFFFC), same-group sibling-word peers (g0: w0/w1/w3,
 * g63: w252/w255), and mid group 31 (w124: 0x7C04) so TSan exercises live
 * leaf-word and sibling-word races while ios_doorbell_service() scans. */
#define NTHREADS 8
#define NREQ 25000
static const unsigned int stress_tids[NTHREADS] = {
    0x0004, 0x0008, 0x0104, 0x03FC, 0x7C04, 0xFC04, 0xFF04, 0xFFFC
};
static int written[NTHREADS], replied[NTHREADS], partial_once[NTHREADS];
static int stop;
static unsigned long long served, partials;

int ios_doorbell_poll_thread( unsigned int tid )
{
    if (test_mode == MODE_UNIT)
    {
        if (unit_polled_n < 512) unit_polled[unit_polled_n] = tid;
        unit_polled_n++;
        for (int i = 0; i < 2; i++)
        {
            if (unit_return_partial[i] && unit_partial_tids[i] == tid)
            {
                unit_return_partial[i] = 0;
                return 1;
            }
        }
        return 0;
    }

    int k;
    for (k = 0; k < NTHREADS; k++) if (stress_tids[k] == tid) break;
    if (k == NTHREADS) { fprintf( stderr, "FAIL: unknown tid 0x%x\n", tid ); exit( 1 ); }
    if (!__atomic_load_n( &written[k], __ATOMIC_ACQUIRE )) return 0;
    if (partial_once[k] && (served % 67) == 0)
    {
        partial_once[k] = 0;
        partials++;
        return 1;
    }
    __atomic_store_n( &written[k], 0, __ATOMIC_RELAXED );
    served++;
    __atomic_store_n( &replied[k], 1, __ATOMIC_RELEASE );
    return 0;
}
''' + service + r'''
static void check_u64( const char *msg, unsigned long long got, unsigned long long want )
{
    if (got != want)
    {
        fprintf( stderr, "FAIL: %s: got 0x%llx (%llu), expected 0x%llx (%llu)\n",
                 msg, got, got, want, want );
        exit( 1 );
    }
}

static void assert_all_clear( const char *ctx )
{
    check_u64( ctx, __atomic_load_n( &ios_srv_bell_l1, __ATOMIC_SEQ_CST ), 0 );
    for (unsigned int w = 0; w < IOS_SRV_BELL_WORDS; w++)
    {
        unsigned long long v = __atomic_load_n( &ios_srv_bell[w], __ATOMIC_SEQ_CST );
        if (v)
        {
            fprintf( stderr, "FAIL: %s: ios_srv_bell[%u] = 0x%llx != 0\n", ctx, w, v );
            exit( 1 );
        }
    }
}

static void run_unit_tests(void)
{
    test_mode = MODE_UNIT;
    ios_srv_wake_sem = 0;

    /* 1. Every group boundary 0..63: first and last valid TID in each group. */
    for (unsigned int g = 0; g < 64; g++)
    {
        unsigned int first_bit = (g == 0) ? 1u : (g * 4u * 64u);
        unsigned int last_bit  = ((g * 4u + 3u) * 64u) + 63u;
        unsigned int tids[2]   = { first_bit << 2, last_bit << 2 };

        for (int j = 0; j < 2; j++)
        {
            unsigned int tid = tids[j];
            __atomic_store_n( &ios_srv_bell_full, 0, __ATOMIC_SEQ_CST );
            ios_wineserver_ring( tid );
            check_u64( "valid tid must not raise full",
                       (unsigned long long)__atomic_load_n( &ios_srv_bell_full, __ATOMIC_SEQ_CST ), 0 );
            check_u64( "l1 bit for group",
                       __atomic_load_n( &ios_srv_bell_l1, __ATOMIC_SEQ_CST ), 1ull << g );

            unit_polled_n = 0;
            ios_doorbell_service();
            check_u64( "single boundary poll count", (unsigned long long)unit_polled_n, 1 );
            check_u64( "single boundary polled tid", unit_polled[0], tid );
            assert_all_clear( "after group boundary service" );
        }
    }

    /* 2. All 4 words inside a group (group 31) and multiple bits in one word. */
    {
        unsigned int tids[5] = {
            (((31u * 4u + 0u) << 6) | 0u) << 2,
            (((31u * 4u + 0u) << 6) | 63u) << 2,
            (((31u * 4u + 1u) << 6) | 17u) << 2,
            (((31u * 4u + 2u) << 6) | 42u) << 2,
            (((31u * 4u + 3u) << 6) | 63u) << 2,
        };
        for (int i = 0; i < 5; i++) ios_wineserver_ring( tids[i] );
        check_u64( "group 31 l1 bit",
                   __atomic_load_n( &ios_srv_bell_l1, __ATOMIC_SEQ_CST ), 1ull << 31 );
        unit_polled_n = 0;
        ios_doorbell_service();
        check_u64( "group 31 multi-word poll count", (unsigned long long)unit_polled_n, 5 );
        for (int i = 0; i < 5; i++) check_u64( "group 31 tid order", unit_polled[i], tids[i] );
        assert_all_clear( "after group 31 multi-word service" );
    }

    /* 3. Invalid TIDs must set ios_srv_bell_full and leave L1 and leaves 0. */
    {
        static const unsigned int bad_tids[] = {
            0u, 1u, 2u, 3u,
            0x10000u, 0x10004u, 0x40002u,
            0xFFFFFFFCu, 0xFFFFFFFFu
        };
        for (size_t i = 0; i < sizeof(bad_tids) / sizeof(bad_tids[0]); i++)
        {
            __atomic_store_n( &ios_srv_bell_full, 0, __ATOMIC_SEQ_CST );
            ios_wineserver_ring( bad_tids[i] );
            check_u64( "invalid tid raises full",
                       (unsigned long long)__atomic_load_n( &ios_srv_bell_full, __ATOMIC_SEQ_CST ), 1 );
            assert_all_clear( "invalid tid leaves bells clear" );
            unit_polled_n = 0;
            ios_doorbell_service();
            check_u64( "invalid tid polls nothing", (unsigned long long)unit_polled_n, 0 );
        }
        __atomic_store_n( &ios_srv_bell_full, 0, __ATOMIC_SEQ_CST );
    }

    /* 4. Unconditional L1 update invariant (preempted peer in same word):
     *    Thread A sets leaf word 255 bit 0 (tid=0xFF00) and is preempted before
     *    setting L1 bit 63. Thread B rings tid=0xFFFC (same word 255, bit 63).
     *    An `if (!old)` bug would skip setting L1 bit 63 and strand both threads! */
    {
        unsigned int tid_a = ((255u << 6) | 0u) << 2;
        unsigned int tid_b = ((255u << 6) | 63u) << 2;
        __atomic_fetch_or( &ios_srv_bell[255], 1ull << 0, __ATOMIC_SEQ_CST );
        check_u64( "preempted peer L1 still 0",
                   __atomic_load_n( &ios_srv_bell_l1, __ATOMIC_SEQ_CST ), 0 );
        ios_wineserver_ring( tid_b );
        check_u64( "second ringer sets L1 bit 63 unconditionally",
                   __atomic_load_n( &ios_srv_bell_l1, __ATOMIC_SEQ_CST ), 1ull << 63 );
        unit_polled_n = 0;
        ios_doorbell_service();
        check_u64( "both preempted and second tids served", (unsigned long long)unit_polled_n, 2 );
        check_u64( "preempted tid_a served", unit_polled[0], tid_a );
        check_u64( "second tid_b served", unit_polled[1], tid_b );
        assert_all_clear( "after preempted-peer test" );
    }

    /* 5. Partial re-ring across group 0 (tid=0x4) and group 63 (tid=0xFFFC). */
    {
        unsigned long long again_before = ios_bell_again;
        unit_partial_tids[0] = 0x4;    unit_return_partial[0] = 1;
        unit_partial_tids[1] = 0xFFFC; unit_return_partial[1] = 1;
        ios_wineserver_ring( 0x4 );
        ios_wineserver_ring( 0xFFFC );

        unit_polled_n = 0;
        ios_doorbell_service();
        check_u64( "partial pass 1 count", (unsigned long long)unit_polled_n, 2 );
        check_u64( "partial pass 1 ios_bell_again", ios_bell_again - again_before, 2 );
        check_u64( "partial pass 1 L1 re-armed",
                   __atomic_load_n( &ios_srv_bell_l1, __ATOMIC_SEQ_CST ), (1ull << 0) | (1ull << 63) );
        check_u64( "partial pass 1 leaf[0] re-armed",
                   __atomic_load_n( &ios_srv_bell[0], __ATOMIC_SEQ_CST ), 1ull << 1 );
        check_u64( "partial pass 1 leaf[255] re-armed",
                   __atomic_load_n( &ios_srv_bell[255], __ATOMIC_SEQ_CST ), 1ull << 63 );

        unit_polled_n = 0;
        ios_doorbell_service();
        check_u64( "partial pass 2 count", (unsigned long long)unit_polled_n, 2 );
        check_u64( "partial pass 2 tid 0", unit_polled[0], 0x4 );
        check_u64( "partial pass 2 tid 1", unit_polled[1], 0xFFFC );
        check_u64( "partial pass 2 no extra again", ios_bell_again - again_before, 2 );
        assert_all_clear( "after partial pass 2" );
    }

    /* 6. Stale L1 bit with empty leaf words drains cleanly. */
    {
        __atomic_store_n( &ios_srv_bell_l1, (1ull << 0) | (1ull << 37) | (1ull << 63), __ATOMIC_SEQ_CST );
        unit_polled_n = 0;
        ios_doorbell_service();
        check_u64( "stale L1 polls 0 threads", (unsigned long long)unit_polled_n, 0 );
        assert_all_clear( "after stale L1 drain" );
    }
}

static void *client( void *arg )
{
    int k = (int)(intptr_t)arg;
    for (int n = 0; n < NREQ; n++)
    {
        partial_once[k] = 1;
        __atomic_store_n( &replied[k], 0, __ATOMIC_RELAXED );
        __atomic_store_n( &written[k], 1, __ATOMIC_RELEASE );
        ios_wineserver_ring( stress_tids[k] );
        while (!__atomic_load_n( &replied[k], __ATOMIC_ACQUIRE )) ;
    }
    return NULL;
}

static void *server( void *arg )
{
    (void)arg;
    while (!__atomic_load_n( &stop, __ATOMIC_ACQUIRE ))
    {
        struct timespec ts;
        clock_gettime( CLOCK_REALTIME, &ts );
        ts.tv_sec += 5;
        if (sem_timedwait( &real_sem, &ts ) && errno == ETIMEDOUT &&
            !__atomic_load_n( &stop, __ATOMIC_ACQUIRE ))
        {
            int busy = 0;
            for (int k = 0; k < NTHREADS; k++)
                busy |= __atomic_load_n( &written[k], __ATOMIC_ACQUIRE );
            if (busy)
            {
                fprintf( stderr, "FAIL: LOST request for 5 s under L1 doorbell\n" );
                exit( 1 );
            }
        }
        if (ios_srv_wake_coalesce)
            __atomic_store_n( &ios_srv_wake_pending, 0, __ATOMIC_SEQ_CST );
        ios_doorbell_service();
        /* Re-rung partial requests rely on the real loop's 1 ms tick. */
        if (__atomic_load_n( &ios_srv_bell_l1, __ATOMIC_SEQ_CST ))
            sem_post( &real_sem );
    }
    return NULL;
}

static void run_stress_test(void)
{
    pthread_t c[NTHREADS], s;
    unsigned long long again_before = ios_bell_again;

    test_mode = MODE_STRESS;
    served = 0;
    partials = 0;
    __atomic_store_n( &stop, 0, __ATOMIC_RELAXED );
    sem_init( &real_sem, 0, 0 );
    ios_srv_wake_sem = 1;
    ios_srv_wake_coalesce = 1;

    if (pthread_create( &s, NULL, server, NULL ) != 0) exit( 1 );
    for (int k = 0; k < NTHREADS; k++)
        if (pthread_create( &c[k], NULL, client, (void *)(intptr_t)k ) != 0) exit( 1 );
    for (int k = 0; k < NTHREADS; k++) pthread_join( c[k], NULL );
    __atomic_store_n( &stop, 1, __ATOMIC_RELEASE );
    sem_post( &real_sem );
    pthread_join( s, NULL );

    check_u64( "stress served requests", served, (unsigned long long)NTHREADS * NREQ );
    if (!partials || (ios_bell_again - again_before) != partials)
    {
        fprintf( stderr, "FAIL: partials=%llu again_delta=%llu\n",
                 partials, ios_bell_again - again_before );
        exit( 1 );
    }
    assert_all_clear( "after stress test" );
}

int main(void)
{
    run_unit_tests();
    run_stress_test();
    printf( "boundaries(64 groups) + preempted-peer + partial(g0,g63) + 8-thread stress ok: "
            "%llu requests, %llu partials\n", served, partials );
    return 0;
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp_path = Path(tmp)

    # Phase 1: deterministic work-skip probe (runs cleanly on both unpatched and patched)
    probe_c = tmp_path / 'probe.c'
    probe_exe = tmp_path / 'probe'
    probe_c.write_text(probe_harness)
    subprocess.run([cc, *base_flags, str(probe_c), '-o', str(probe_exe)], check=True)
    probe_res = subprocess.run([str(probe_exe)], capture_output=True, text=True, timeout=60)
    if probe_res.returncode != 0:
        sys.stderr.write(probe_res.stderr)
        sys.exit(probe_res.returncode)
    print('PASS [probe]:', probe_res.stdout.strip())

    # Phase 2: full boundary + concurrency stress under ASan+UBSan and TSan
    full_c = tmp_path / 'full.c'
    full_c.write_text(full_harness)
    for label, san_flags in [
        ('ASan+UBSan', ['-fsanitize=address,undefined', '-fno-omit-frame-pointer']),
        ('TSan', ['-fsanitize=thread', '-fno-omit-frame-pointer']),
    ]:
        exe = tmp_path / f'full_{label.replace("+", "_")}'
        subprocess.run([cc, *base_flags, *san_flags, str(full_c), '-o', str(exe)], check=True)
        env = dict(os.environ)
        env['UBSAN_OPTIONS'] = 'halt_on_error=1:print_stacktrace=1'
        env['ASAN_OPTIONS'] = 'detect_leaks=0:halt_on_error=1'
        env['TSAN_OPTIONS'] = 'halt_on_error=1'
        res = subprocess.run([str(exe)], env=env, capture_output=True, text=True, timeout=300)
        if res.returncode != 0:
            sys.stderr.write(f'FAIL [{label}]:\n{res.stderr}\n{res.stdout}\n')
            sys.exit(res.returncode)
        print(f'PASS [{label}]:', res.stdout.strip())
