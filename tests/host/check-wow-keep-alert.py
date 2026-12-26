#!/usr/bin/env python3
"""wow-keep-alert: a wake meant for a game's 32-bit code is not lost when FEX waits on the same thread; no Wine runs.

FINAL FANTASY X/X-2 HD Remaster on build 221 stood still after 6 frames: a 32-bit worker slept for good on a FREE lock
("[waiters]  tid=0168 addr=0x723447099a age=101s INF w0=00000002 w1=00000000").  The 32-bit and the 64-bit ntdll share
one "alerted" flag per thread, so a FEX lock wait between the 32-bit queueing and its wait system call used up the wake.

Compiles RtlWaitOnAddress / RtlWakeAddressSingle from wine/dlls/ntdll/sync.c twice in one program (as the 64-bit and as
the 32-bit ntdll, each with its own wait table) on one flag per thread, puts a 64-bit wait where FEX has it, and checks:
  1. switch off: the lost wake is reproduced (the 32-bit wait sleeps until the test ends it);
  2. switch on: the same order returns, and the log line is printed;
  3. switch on, but no WoW64 thread: nothing changes (no line, no extra alert);
  4. switch on, both wakes at once (one flag left): the 32-bit wait still returns;
  5. a 64-bit wait that times out still times out, and gives the 32-bit wake back;
  6. a hand-off stress run with switch on finishes; the same run with switch off loses wakes.
Usage: check-wow-keep-alert.py [path to sync.c]      Needs python3 and a C compiler.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
src = Path(sys.argv[1] if len(sys.argv) > 1 else root / 'wine/dlls/ntdll/sync.c').read_text()


def cut(first, last):
    a = src.index(first)
    return src[a:src.index(last, a)]


structs = cut('struct futex_entry\n', '#ifdef _WIN64\n/* Must match')
compare = cut('static BOOL compare_addr(', '/* iOS-Madeira bnet-woa-recheck')
keep = cut('#ifdef _WIN64\n/* iOS-Madeira wow-keep-alert', '/***********************************************************************\n *           RtlWaitOnAddress')
wait = cut('NTSTATUS WINAPI RtlWaitOnAddress(', '/***********************************************************************\n *           RtlWakeAddressAll')
wake = cut('void WINAPI RtlWakeAddressSingle(', '/*************************************************************************\n *           RtlInitializeSListHead')
assert wait.count('futex_entry_wait(') == 2 and 'NtWaitForAlertByThreadId' not in wait
part = structs + '''
static struct futex_queue futex_queues[256];
static struct futex_queue *get_futex_queue( const void *addr ) { return &futex_queues[((ULONG_PTR)addr >> 4) % 256]; }
''' + compare + keep + wait + wake

common = r'''
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
typedef int BOOL; typedef int LONG; typedef unsigned int DWORD, ULONG; typedef int NTSTATUS; typedef uintptr_t ULONG_PTR, DWORD_PTR;
typedef size_t SIZE_T; typedef void *HANDLE; typedef unsigned char UCHAR; typedef unsigned short USHORT; typedef uint64_t ULONG64;
typedef long long LONGLONG; typedef int WCHAR; typedef union { LONGLONG QuadPart; } LARGE_INTEGER;
#define TRUE 1
#define FALSE 0
#define WINAPI
#define STATUS_SUCCESS 0
#define STATUS_ALERTED 0x101
#define STATUS_TIMEOUT 0x102
#define STATUS_INVALID_PARAMETER ((NTSTATUS)0xc000000d)
#define ULongToHandle(x) ((HANDLE)(ULONG_PTR)(x))
#define InterlockedIncrement(p) __sync_add_and_fetch(p, 1)
#define InterlockedDecrement(p) __sync_sub_and_fetch(p, 1)
#define InterlockedIncrement64(p) __sync_add_and_fetch(p, 1)
#define InterlockedExchange(p, v) __atomic_exchange_n(p, v, __ATOMIC_SEQ_CST)
#define ReadPointerAcquire(p) __atomic_load_n(p, __ATOMIC_ACQUIRE)
#define WritePointerRelease(p, v) __atomic_store_n(p, v, __ATOMIC_RELEASE)
struct list { struct list *next, *prev; };
#define list_init(l) ((l)->next = (l)->prev = (l))
static inline void list_add_tail( struct list *l, struct list *e ) { e->next = l; e->prev = l->prev; l->prev->next = e; l->prev = e; }
static inline void list_remove( struct list *e ) { e->next->prev = e->prev; e->prev->next = e->next; }
#define LIST_FOR_EACH_ENTRY(e, l, t, f) for ((e) = (t *)((char *)(l)->next - offsetof(t, f)); &(e)->f != (l); (e) = (t *)((char *)(e)->f.next - offsetof(t, f)))
typedef struct { WCHAR *Environment; } RTL_USER_PROCESS_PARAMETERS;
typedef struct { RTL_USER_PROCESS_PARAMETERS *ProcessParameters; } PEB;
typedef struct { HANDLE UniqueThread; } CLIENT_ID;
typedef struct { CLIENT_ID ClientId; LONG WowTebOffset; void *Instrumentation[11]; PEB *Peb; } TEB;
extern __thread TEB teb;
#define NtCurrentTeb() (&teb)
#define GetCurrentThreadId() ((DWORD)(ULONG_PTR)teb.ClientId.UniqueThread)
#define TRACE(...) do {} while (0)
#define ERR(...) log_line( __VA_ARGS__ )
void log_line( const char *fmt, ... );
NTSTATUS NtAlertThreadByThreadId( HANDLE tid );
static struct { long long woa_waits, woa_wake_single; } ios_xp_nt __attribute__((unused));
static int ios_sync_lean __attribute__((unused)) = 1, ios_futex_no_fastpath __attribute__((unused));
static const void *ios_pump_wait_addr __attribute__((unused)), *ios_pump_wait_queue __attribute__((unused));
static inline void ios_srw_dump_park( const void *a ) {}
static inline void ios_futex_note_wake( const char *h, const void *a, const void *q, int f ) {}
static inline int ios_woa_recheck_ms(void) { return 0; }
static inline int ios_woa_split_on(void) { return 0; }
static inline void spin_lock( LONG *l ) { while (__sync_val_compare_and_swap( l, 0, -1 )) sched_yield(); }
static inline void spin_unlock( LONG *l ) { __atomic_store_n( l, 0, __ATOMIC_SEQ_CST ); }
struct futex_queue; struct futex_entry;
static LONG ios_woa_lost_n __attribute__((unused));
#define ios_woa_split_note(...) do {} while (0)
'''
host = '#include <sched.h>\n' + common + '''
#define _WIN64 1
#define RtlWaitOnAddress host_wait
#define RtlWakeAddressSingle host_wake
NTSTATUS flag_wait( const void *addr, const LARGE_INTEGER *timeout );
#define NtWaitForAlertByThreadId flag_wait
''' + part + '''
void host_reset(void) { wow_keep_alert_state = -1; wow_keep_alert_n = 0; }
'''
guest = '#include <sched.h>\n' + common + '''
#undef _WIN64
#define RtlWaitOnAddress guest_wait
#define RtlWakeAddressSingle guest_wake
NTSTATUS wow64_syscall_wait( const void *addr, const LARGE_INTEGER *timeout );
#define NtWaitForAlertByThreadId wow64_syscall_wait
''' + part
main = '#include <sched.h>\n' + common + r'''
#undef assert
#define assert(x) do { if (!(x)) { printf( "FAIL line %d: %s\n", __LINE__, #x ); exit( 1 ); } } while (0)
__thread TEB teb;
NTSTATUS host_wait( const void *, const void *, SIZE_T, const LARGE_INTEGER * ); void host_wake( const void * ); void host_reset(void);
NTSTATUS guest_wait( const void *, const void *, SIZE_T, const LARGE_INTEGER * ); void guest_wake( const void * );
static RTL_USER_PROCESS_PARAMETERS pp; static PEB peb = { &pp };
static WCHAR env_on[] = L"A=1\0B=2\0",  /* no line: on (wow-keep-alert-all) */
     env_off[] = L"A=1\0MADEIRA_WOW_KEEP_ALERT=0\0";
static int lines; static char last[512];
void log_line( const char *fmt, ... ) { va_list a; char b[512]; va_start( a, fmt ); vsnprintf( b, sizeof(b), fmt, a ); va_end( a );
    if (strstr( b, "[wow-alert] #" )) { __sync_fetch_and_add( &lines, 1 ); strcpy( last, b ); } }
/* the unix side: one auto-reset flag per thread id */
static struct { pthread_mutex_t m; pthread_cond_t c; int set, killed; } flags[16];
static int alerts;
NTSTATUS NtAlertThreadByThreadId( HANDLE tid ) { int i = (int)(ULONG_PTR)tid; __sync_fetch_and_add( &alerts, 1 );
    pthread_mutex_lock( &flags[i].m ); flags[i].set = 1; pthread_cond_signal( &flags[i].c ); pthread_mutex_unlock( &flags[i].m ); return 0; }
static __thread int give_up_ms;   /* the test's own way out of "asleep forever" */
static int asleep_forever;
NTSTATUS flag_wait( const void *addr, const LARGE_INTEGER *timeout )
{
    int i = (int)GetCurrentThreadId(), ret = 0; NTSTATUS st; struct timespec ts;
    long long ns = timeout ? -timeout->QuadPart * 100 : give_up_ms * 1000000LL;
    clock_gettime( CLOCK_REALTIME, &ts ); ns += ts.tv_nsec; ts.tv_sec += ns / 1000000000; ts.tv_nsec = ns % 1000000000;
    pthread_mutex_lock( &flags[i].m );
    while (!flags[i].set && ret != ETIMEDOUT) ret = pthread_cond_timedwait( &flags[i].c, &flags[i].m, &ts );
    st = flags[i].set ? STATUS_ALERTED : STATUS_TIMEOUT; flags[i].set = 0;
    pthread_mutex_unlock( &flags[i].m );
    if (st == STATUS_TIMEOUT && !timeout) { __sync_fetch_and_add( &asleep_forever, 1 ); }
    return st;
}
static void (*fex_before_syscall)(void);
NTSTATUS wow64_syscall_wait( const void *addr, const LARGE_INTEGER *timeout )
{ if (fex_before_syscall) fex_before_syscall(); return flag_wait( addr, timeout ); }

static void ms( int n ) { usleep( n * 1000 ); }
static void thread_init( int id, int wow ) { teb.ClientId.UniqueThread = (HANDLE)(ULONG_PTR)id; teb.WowTebOffset = wow; teb.Peb = &peb; give_up_ms = 700; }
static LONG guest_word __attribute__((aligned(64))), host_word __attribute__((aligned(64)));
static int both_at_once, host_timeout_ms, in_host; static NTSTATUS host_ret;
static void one_host_wait(void)
{
    LONG v = 0; LARGE_INTEGER t; t.QuadPart = -10000LL * host_timeout_ms;
    __atomic_store_n( &in_host, 1, __ATOMIC_SEQ_CST );
    do host_ret = host_wait( &host_word, &v, 4, host_timeout_ms ? &t : NULL );
    while (host_ret != STATUS_TIMEOUT && !__atomic_load_n( &host_word, __ATOMIC_SEQ_CST ));
}
static void *waker( void *arg )
{
    thread_init( 2, (int)(intptr_t)arg );
    while (!__atomic_load_n( &in_host, __ATOMIC_SEQ_CST )) ms( 1 );
    ms( 30 );
    __atomic_store_n( &guest_word, 1, __ATOMIC_SEQ_CST ); guest_wake( &guest_word );   /* the 32-bit lock is released */
    if (!both_at_once) ms( 60 );
    if (!host_timeout_ms) { __atomic_store_n( &host_word, 1, __ATOMIC_SEQ_CST ); host_wake( &host_word ); }   /* FEX's lock */
    return NULL;
}
static NTSTATUS scene( const WCHAR *env, int wow )
{
    pthread_t t; LONG v = 0; NTSTATUS st;
    pp.Environment = (WCHAR *)env; host_reset(); thread_init( 1, wow );
    guest_word = host_word = in_host = lines = alerts = asleep_forever = 0; flags[1].set = 0;
    fex_before_syscall = one_host_wait;
    pthread_create( &t, NULL, waker, (void *)(intptr_t)wow );
    st = guest_wait( &guest_word, &v, 4, NULL );
    pthread_join( t, NULL ); fex_before_syscall = NULL;
    return st;
}

/* stress: two threads hand a 32-bit word back and forth, each with a 64-bit wait in front of its wait system call */
#define ROUNDS 3000
static LONG turn __attribute__((aligned(64))), gate[2] __attribute__((aligned(64)));
static pthread_t gate_thread; static int stop_gate;
static void *gate_waker( void *arg )
{
    thread_init( 7, 0x2000 );
    while (!__atomic_load_n( &stop_gate, __ATOMIC_SEQ_CST ))
        for (int i = 0; i < 2; i++) if (__atomic_load_n( &gate[i], __ATOMIC_SEQ_CST ))
        { __atomic_store_n( &gate[i], 0, __ATOMIC_SEQ_CST ); host_wake( &gate[i] ); }
    return NULL;
}
static void stress_host_wait(void)
{
    LONG *g = &gate[GetCurrentThreadId() - 3], one = 1;
    __atomic_store_n( g, 1, __ATOMIC_SEQ_CST );
    while (__atomic_load_n( g, __ATOMIC_SEQ_CST )) host_wait( g, &one, 4, NULL );
}
static void *player( void *arg )
{
    int me = (int)(intptr_t)arg; thread_init( 3 + me, 0x2000 ); give_up_ms = 20;
    for (int r = 0; r < ROUNDS; r++)
    {
        LONG other = !me;
        while (__atomic_load_n( &turn, __ATOMIC_SEQ_CST ) != me) guest_wait( &turn, &other, 4, NULL );
        __atomic_store_n( &turn, !me, __ATOMIC_SEQ_CST ); guest_wake( &turn );
    }
    return NULL;
}
static int stress( const WCHAR *env )
{
    pthread_t a, b; pp.Environment = (WCHAR *)env; host_reset(); turn = gate[0] = gate[1] = stop_gate = asleep_forever = lines = 0;
    fex_before_syscall = stress_host_wait;
    pthread_create( &gate_thread, NULL, gate_waker, NULL );
    pthread_create( &a, NULL, player, (void *)0 ); pthread_create( &b, NULL, player, (void *)1 );
    pthread_join( a, NULL ); pthread_join( b, NULL ); stop_gate = 1; pthread_join( gate_thread, NULL ); fex_before_syscall = NULL;
    return asleep_forever;
}
int main(void)
{
    int n; for (int i = 0; i < 16; i++) { pthread_mutex_init( &flags[i].m, NULL ); pthread_cond_init( &flags[i].c, NULL ); }
    scene( env_off, 0x2000 ); assert( guest_word == 1 && asleep_forever == 1 && !lines );
    puts( "1. off: the 32-bit wait sleeps on although its word was released (the freeze)" );
    assert( scene( env_on, 0x2000 ) == 0 && !asleep_forever && lines == 1 && strstr( last, "tid=0001" ) );
    puts( "2. on: the 32-bit wait returns; 1 [wow-alert] line" );
    scene( env_on, 0 ); assert( asleep_forever == 1 && !lines && alerts == 2 );
    puts( "3. on, not a 32-bit process: unchanged" );
    both_at_once = 1; for (int i = 0; i < 20; i++) { scene( env_on, 0x2000 ); assert( !asleep_forever ); }
    puts( "4. on, both wakes together, 20 times: the 32-bit wait returns" );
    both_at_once = 0; host_timeout_ms = 100; assert( scene( env_on, 0x2000 ) == 0 && !asleep_forever && host_ret == STATUS_TIMEOUT );
    host_timeout_ms = 0; puts( "5. on, the 64-bit wait times out: still a timeout, the 32-bit wait returns" );
    n = stress( env_on ); assert( n == 0 ); printf( "6. stress on: %d of %d waits lost (%d wakes kept)", n, 2 * ROUNDS, lines );
    n = stress( env_off ); printf( "; off: %d lost\n", n ); assert( n > 0 );
    puts( "PASS" ); return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    d = Path(d)
    for name, text in (('host.c', host), ('guest.c', guest), ('main.c', main)):
        (d / name).write_text(text)
    subprocess.run([os.environ.get('CC', 'cc'), '-std=gnu11', '-O2', '-w', '-pthread', '-o', str(d / 't'),
                    str(d / 'host.c'), str(d / 'guest.c'), str(d / 'main.c')], check=True)
    sys.exit(subprocess.run([str(d / 't')], timeout=110).returncode)
