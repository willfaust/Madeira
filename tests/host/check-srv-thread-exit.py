#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""A thread's exit reaches the server without a periodic scan; no Wine runs.

The server learns that a thread is gone from the EOF on its request pipe. The exiting thread
closed the pipe without ringing the doorbell, so the server read it only on its 10 ms scan and
every wait on that thread waited as long. pthread_exit_wrapper now rings after the close.

Compiles the production pthread_exit_wrapper (build/ntdll-unix/thread_ios.c) and server code
(build/wineserver/fd_ios.c: the bells; request_ios.c: ios_doorbell_poll_thread, read_request,
write_reply) against real pipes. The model's server loop looks at the bells on every wake and 1 ms
tick, as the real one does, but never scans the pipes, so an exit that depends on a scan stops and
is reported. Built once with ASan and UBSan and once with TSan. Checks:
  - the ring names the exiting thread, once, after the pipe is closed and the rest is cleaned up;
  - 64 threads exiting at once, round after round, are all seen, each killed exactly once, also
    with half a request in the pipe or a reply still to be written;
  - a thread the server has already killed or forgotten rings without effect;
  - a native thread without a TEB exits without a ring.
Needs python3 and a C compiler with pthreads (CC, default cc).
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
ntdll = (root / 'build/ntdll-unix/thread_ios.c').read_text()
req = (root / 'build/wineserver/request_ios.c').read_text()
fd = (root / 'build/wineserver/fd_ios.c').read_text()


def function(source, head):
    start = source.index(head)
    return source[start:source.index('\n}\n', start) + 3]


bells = fd[fd.index('static volatile int ios_srv_wake_pending;'):]
bells = bells[:bells.index('\n}\n', bells.index('void ios_wineserver_ring(')) + 3]
service = fd[fd.index('static unsigned long long ios_bell_threads, ios_bell_again;'):]
service = service[:service.index('\n#endif', service.index('static void ios_doorbell_service(void)'))]
server = ''.join(function(req, head) for head in (
    'void write_reply( struct thread *thread )',
    'int ios_doorbell_poll_thread( unsigned int tid )',
    'void read_request( struct thread *thread )'))
client = function((root / 'build/ntdll-unix/server_ios.c').read_text(), 'BOOL ios_srv_more_rings(void)') + function(ntdll, 'static DECLSPEC_NORETURN void pthread_exit_wrapper( int status )')

harness = r'''
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "madeira_cfg.h"   /* ios_srv_switch: madeira.cfg, then the environment */

/* ---- the wake: a counted semaphore ---- */
typedef int semaphore_t;
typedef unsigned int mach_port_t;
#define IOS_IOSTUCK_TIDS 1024
static struct { unsigned int calls, fails; int ret, err; unsigned long long t_ns; } ios_iostuck_rd[IOS_IOSTUCK_TIDS];
struct thread;
static void ios_iostuck_note( struct thread *t, int ret, int err ) { (void)t; (void)ret; (void)err; }
static semaphore_t ios_srv_wake_sem = 1;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;   /* the semaphore and the dead count */
static pthread_cond_t sem_ready = PTHREAD_COND_INITIALIZER, died = PTHREAD_COND_INITIALIZER;
static int sem_count, dead;
static void semaphore_signal( semaphore_t s )
{
    (void)s;
    pthread_mutex_lock( &lock );
    sem_count++;
    pthread_cond_signal( &sem_ready );
    pthread_mutex_unlock( &lock );
}

/* ---- the server ---- */
typedef unsigned int data_size_t;
struct request_header { int req; data_size_t request_size, reply_size; };
union generic_request { struct request_header request_header; int pad[16]; };
''' + bells + r'''
#define THREADS 64
struct fd { int unix_fd, events; struct thread *thread; };
struct process { unsigned int id; };
struct thread
{
    unsigned int id;
    struct process *process;
    struct fd *request_fd, *reply_fd, request, reply;
    union generic_request req;
    void *req_data, *reply_data;
    data_size_t req_toread, reply_size, reply_towrite;
    int kills;
};
static struct process process1 = { 0x20 };
static struct thread threads[THREADS];
static int get_unix_fd( struct fd *fd ) { return fd->unix_fd; }
static void set_fd_events( struct fd *fd, int events ) { fd->events = events; }
static void clear_error(void) {}
static void release_object( struct thread *thread ) { (void)thread; }
static struct thread *get_thread_from_id( unsigned int id )
{
    int i;
    for (i = 0; i < THREADS; i++) if (threads[i].id == id) return &threads[i];
    return NULL;
}
static void kill_thread( struct thread *thread, int violent )
{
    (void)violent;
    close( thread->request.unix_fd );
    close( thread->reply.unix_fd );
    free( thread->req_data );
    free( thread->reply_data );
    thread->req_data = thread->reply_data = NULL;
    thread->request_fd = thread->reply_fd = NULL;
    thread->kills++;
    pthread_mutex_lock( &lock );
    dead++;
    pthread_cond_signal( &died );
    pthread_mutex_unlock( &lock );
}
#define fatal_protocol_error( thread, ... ) do { fprintf( stderr, __VA_ARGS__ ); exit( 1 ); } while (0)
static void call_req_handler( struct thread *thread ) { fatal_protocol_error( thread, "unexpected request\n" ); }
void read_request( struct thread *thread );
void ios_fd_poll_in( struct fd *fd ) { if (fd->events & POLLIN) read_request( fd->thread ); }
''' + server + service + r'''
static int stop;
static pthread_mutex_t server = PTHREAD_MUTEX_INITIALIZER;   /* the thread table; exiting threads never take it */
static void *server_loop( void *arg )
{
    (void)arg;
    while (!__atomic_load_n( &stop, __ATOMIC_ACQUIRE ))
    {
        struct timespec ts;
        int err = 0;
        pthread_mutex_lock( &lock );
        clock_gettime( CLOCK_REALTIME, &ts );
        if ((ts.tv_nsec += 1000000) >= 1000000000) { ts.tv_nsec -= 1000000000; ts.tv_sec++; }
        while (!sem_count && !err) err = pthread_cond_timedwait( &sem_ready, &lock, &ts );
        if (sem_count) sem_count--;
        pthread_mutex_unlock( &lock );
        __atomic_store_n( &ios_srv_wake_pending, 0, __ATOMIC_SEQ_CST );
        pthread_mutex_lock( &server );
        ios_doorbell_service();   /* half a request stays rung until its thread rings again */
        pthread_mutex_unlock( &server );
    }
    return NULL;
}
static void wait_dead( int count )
{
    struct timespec ts;
    int err = 0;
    clock_gettime( CLOCK_REALTIME, &ts );
    ts.tv_sec += 20;
    pthread_mutex_lock( &lock );
    while (dead < count && !err) err = pthread_cond_timedwait( &died, &lock, &ts );
    if (err)
    {
        fprintf( stderr, "STUCK: the server saw %d of %d exits, the others wait for its scan\n", dead, count );
        exit( 1 );
    }
    pthread_mutex_unlock( &lock );
}

/* ---- the exiting thread ---- */
#define DECLSPEC_NORETURN __attribute__((noreturn))
#define UIntToPtr(x) ((void *)(uintptr_t)(x))
#define HandleToULong(h) ((unsigned int)(uintptr_t)(h))
typedef uintptr_t ULONG_PTR;
struct thread_data { int alert_fd, request_fd, reply_fd, wait_fd[2]; };
struct fake_teb
{
    struct { void *UniqueProcess, *UniqueThread; } ClientId;
    void *Peb;
    unsigned long long pad[0x300];   /* the FEX lock stamps at 0x16f0, read as zero */
};
static __thread struct thread_data tdata;
static __thread struct fake_teb teb, *teb_ptr;
typedef int BOOL;
static struct thread_data *get_thread_data(void) { return &tdata; }
static struct thread_data *ntdll_get_thread_data(void) { return &tdata; }
static struct fake_teb *NtCurrentTeb(void) { return teb_ptr; }
pthread_key_t ios_teb_tls_key;
static __thread unsigned int gone, qos_gone;
void ios_thread_died( unsigned tid ) { gone = tid; }
void ios_alert_waiter_thread_exit( void *tid ) { (void)tid; }
void ios_thread_qos_exit( unsigned tid ) { qos_gone = tid; }
unsigned int (*ios_hold_release_lookup(void *peb))(void *, unsigned long long *, unsigned int *, unsigned int *)
{
    (void)peb;
    return NULL;
}
static int rings, alone;   /* alone: no other thread can reuse the descriptor numbers */
void exit_ring( unsigned int tid )
{
    __atomic_fetch_add( &rings, 1, __ATOMIC_SEQ_CST );
    if (tid != HandleToULong( teb.ClientId.UniqueThread ))
    { fprintf( stderr, "rang for %x\n", tid ); exit( 1 ); }
    if (alone && fcntl( tdata.request_fd, F_GETFD ) != -1)
    { fprintf( stderr, "rang before the request pipe was closed\n" ); exit( 1 ); }
    if (gone != tid || qos_gone != tid || pthread_getspecific( ios_teb_tls_key ))
    { fprintf( stderr, "rang before the thread had cleaned up\n" ); exit( 1 ); }
    ios_wineserver_ring( tid );
}
#define ios_wineserver_ring exit_ring
''' + client + r'''
#undef ios_wineserver_ring

enum { PLAIN, HALF_REQUEST, REPLY_PENDING, KILLED, FORGOTTEN, KINDS };
static pthread_barrier_t_ *gate;
static void *exiting( void *arg )
{
    int k = (int)(long)arg;
    union generic_request half;

    if (k >= 0)
    {
        struct thread *t = &threads[k];
        tdata = ((struct thread_data *)t->process)[0];
        t->process = &process1;
        teb.ClientId.UniqueThread = UIntToPtr( 0x24 + 4 * k * 37 );
        teb_ptr = &teb;
        pthread_setspecific( ios_teb_tls_key, &teb );
        if (k % KINDS == HALF_REQUEST)
        {
            memset( &half, 0, sizeof(half) );
            half.request_header.request_size = 5000;
            if (write( tdata.request_fd, &half, sizeof(half) ) != sizeof(half)) exit( 1 );
        }
    }
    gate_wait( gate );
    pthread_exit_wrapper( 0 );
}
/* starts count threads, lets them exit together and waits until the server has seen each */
static void round_of( int count )
{
    static struct thread_data data[THREADS];
    pthread_t id[THREADS];
    int i, k, before, expect = 0;
    struct gate g = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, count };

    gate = &g;
    alone = count == 1;
    pthread_mutex_lock( &server );   /* a late ring of the last round may still be served */
    before = dead;
    for (k = 0; k < count; k++)
    {
        struct thread *t = &threads[k];
        int request[2], reply[2], kind = k % KINDS;

        if (pipe( request ) || pipe( reply ) || pipe( data[k].wait_fd )) { perror( "pipe" ); exit( 1 ); }
        fcntl( request[0], F_SETFL, O_NONBLOCK );
        fcntl( reply[1], F_SETFL, O_NONBLOCK );
        memset( t, 0, sizeof(*t) );
        t->request = (struct fd){ request[0], POLLIN, t };
        t->reply = (struct fd){ reply[1], 0, t };
        t->request_fd = &t->request;
        t->reply_fd = &t->reply;
        data[k].alert_fd = -1;
        data[k].request_fd = request[1];
        data[k].reply_fd = reply[0];
        t->process = (struct process *)&data[k];   /* taken and replaced by the thread */
        if (kind == REPLY_PENDING)
        {
            t->reply_data = calloc( 1, t->reply_size = t->reply_towrite = 100 );
            t->request.events = 0;
        }
        if (kind == KILLED || kind == FORGOTTEN)
        {
            close( request[0] );
            close( reply[1] );
            t->request_fd = t->reply_fd = NULL;
        }
        else expect++;
        __atomic_store_n( &t->id, kind == FORGOTTEN ? 0 : 0x24 + 4 * k * 37, __ATOMIC_SEQ_CST );
    }
    pthread_mutex_unlock( &server );
    for (k = 0; k < count; k++) if (pthread_create( &id[k], NULL, exiting, (void *)(long)k )) exit( 1 );
    for (k = 0; k < count; k++) pthread_join( id[k], NULL );
    wait_dead( before + expect );
    pthread_mutex_lock( &server );
    for (i = 0; i < count; i++)
        if (threads[i].kills != (i % KINDS != KILLED && i % KINDS != FORGOTTEN))
        { fprintf( stderr, "thread %d killed %d times\n", i, threads[i].kills ); exit( 1 ); }
    pthread_mutex_unlock( &server );
}

int main(void)
{
    pthread_t loop, native;
    struct gate g = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 1 };
    int i;

    signal( SIGPIPE, SIG_IGN );
    ios_srv_wake_coalesce = 1;
    pthread_key_create( &ios_teb_tls_key, NULL );
    pthread_create( &loop, NULL, server_loop, NULL );
    for (i = 0; i < 20; i++) round_of( 1 );
    if (rings != 20) { fprintf( stderr, "%d rings for 20 exits\n", rings ); return 1; }
    for (i = 0; i < 100; i++) round_of( THREADS );
    i = rings;
    gate = &g;
    pthread_create( &native, NULL, exiting, (void *)-1l );
    pthread_join( native, NULL );
    if (rings != i) { fprintf( stderr, "a thread without a TEB rang\n" ); return 1; }
    __atomic_store_n( &stop, 1, __ATOMIC_RELEASE );
    semaphore_signal( 1 );
    pthread_join( loop, NULL );
    printf( "%d exits, %d of them seen by the server as EOF, no scan needed\n", rings, dead );
    return 0;
}
'''
gates = r'''
struct gate { pthread_mutex_t lock; pthread_cond_t open; int left; };   /* macOS has no pthread_barrier_t */
static void gate_wait( struct gate *g )
{
    pthread_mutex_lock( &g->lock );
    if (!--g->left) pthread_cond_broadcast( &g->open );
    while (g->left > 0) pthread_cond_wait( &g->open, &g->lock );
    pthread_mutex_unlock( &g->lock );
}
'''
harness = harness.replace('static pthread_barrier_t_ *gate;', gates.strip('\n') + '\nstatic struct gate *gate;')

# The loop peeks at each bell word with a plain read before it takes it atomically. A bit it misses is
# seen on the next pass; every request rings the same way. Atomic for TSan, so that it reports the rest.
peek = 'if (!ios_srv_bell[w]) continue;'
assert harness.count(peek) + harness.count('if (!__atomic_load_n( &ios_srv_bell[w], __ATOMIC_ACQUIRE )) continue;') == 1


def run(tmp, sanitizer):
    exe = Path(tmp) / sanitizer[:4]
    c = exe.with_suffix('.c')
    c.write_text(harness if sanitizer != 'thread' else harness.replace(
        peek, 'if (!__atomic_load_n( &ios_srv_bell[w], __ATOMIC_RELAXED )) continue;'))
    subprocess.run([os.environ.get('CC', 'cc'), '-O2', '-g', '-pthread', '-std=gnu11', '-Wall',
                    '-Wno-unused-function', '-Wno-sign-compare', f'-fsanitize={sanitizer}',
                    '-fno-sanitize-recover=undefined', '-I', str(root / 'build'), str(c), '-o', str(exe)], check=True)
    out = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120,
                         env=dict(os.environ, ASAN_OPTIONS='detect_leaks=0'))
    if out.returncode:
        err = ''.join(line for line in out.stderr.splitlines(True) if not line.startswith('[srv-own]'))
        return f'FAIL ({sanitizer}): ' + (err.strip()[-3000:] or f'exit {out.returncode}')
    return f'PASS ({sanitizer}): ' + out.stdout.strip()


with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor() as pool:
    results = list(pool.map(lambda sanitizer: run(tmp, sanitizer), ('address,undefined', 'thread')))
print('\n'.join(results))
raise SystemExit(any(result.startswith('FAIL') for result in results))
