#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Server requests and replies larger than a pipe need no periodic scan; no Wine runs.

A thread's request and reply pipes hold at most 64 KB. A larger request filled its pipe before
the client rang the server, so each 64 KB waited for the 10 ms scan, and each 64 KB of a large
reply for the 1 ms one (a 1 MB pipe write and read took ~0.2 s). Now send_request writes pieces
of one pipe and rings after each, and a client still reading a reply rings for the rest.

Compiles the production client (build/ntdll-unix/server_ios.c: send_request, read_reply_data,
ios_read_reply_guest, wait_reply, server_call_unlocked) and server (build/wineserver/
request_ios.c: write_reply, send_reply, ios_doorbell_poll_thread, read_request; fd_ios.c: the
bells) against real pipes and an echo handler. The model's server loop has NO periodic scan, it
runs only when rung, so a transfer that depends on a scan stops and is reported. Checks:
  - every byte of request and reply at sizes around the header, 16 KB, 64 KB and 1 MB, in one to
    five parts, large in both directions at once, from eight threads;
  - a request that fits the pipe is still exactly one write; no write is larger than the pipe;
  - short writes and EINTR in the middle of any part lose nothing;
  - a pipe the server closes in the middle of a request ends the client thread as before.
Needs python3 and a C compiler with pthreads (CC, default cc).
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
ntdll = (root / 'build/ntdll-unix/server_ios.c').read_text()
req = (root / 'build/wineserver/request_ios.c').read_text()
fd = (root / 'build/wineserver/fd_ios.c').read_text()


def function(source, head):
    start = source.index(head)
    return source[start:source.index('\n}\n', start) + 3]


bells = fd[fd.index('static volatile int ios_srv_wake_pending;'):]
bells = bells[:bells.index('\n}\n', bells.index('void ios_wineserver_ring(')) + 3]
service = fd[fd.index('static unsigned long long ios_bell_threads, ios_bell_again;'):]
service = service[:service.index('\n#endif', service.index('static void ios_doorbell_service(void)'))]
x18 = '__asm__ volatile("mov %0, x18" : "=r"(x18_val));'

client = ''.join(function(ntdll, head) for head in (
    'BOOL ios_srv_more_rings(void)',
    'static unsigned int send_request( int request_fd, const struct __server_request_info *req )',
    'static BOOL read_reply_data( void *buffer, size_t size )',
    'static BOOL ios_read_reply_guest( void *buffer, size_t size, int req, BOOL *fault )',
    'static inline unsigned int wait_reply( struct __server_request_info *req )',
    'unsigned int server_call_unlocked( void *req_ptr )')).replace(x18, 'x18_val = 0;')
server = ''.join(function(req, head) for head in (
    'void write_reply( struct thread *thread )',
    'static void send_reply( union generic_reply *reply )',
    'int ios_doorbell_poll_thread( unsigned int tid )',
    'void read_request( struct thread *thread )'))

harness = r'''
#define WINE_IOS 1
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/uio.h>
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
static pthread_mutex_t sem_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t sem_ready = PTHREAD_COND_INITIALIZER;
static int sem_count;
static void semaphore_signal( semaphore_t s )
{
    (void)s;
    pthread_mutex_lock( &sem_lock );
    sem_count++;
    pthread_cond_signal( &sem_ready );
    pthread_mutex_unlock( &sem_lock );
}
static int sem_wait_5s(void)   /* 0 when nothing rang for 5 s */
{
    struct timespec ts;
    int err = 0;
    clock_gettime( CLOCK_REALTIME, &ts );
    ts.tv_sec += 5;
    pthread_mutex_lock( &sem_lock );
    while (!sem_count && !err) err = pthread_cond_timedwait( &sem_ready, &sem_lock, &ts );
    if (!err) sem_count--;
    pthread_mutex_unlock( &sem_lock );
    return !err;
}

/* ---- shared protocol types ---- */
typedef int BOOL;
#define TRUE 1
#define FALSE 0
#define STATUS_SUCCESS                0x00000000
#define STATUS_ACCESS_VIOLATION       0xC0000005
#define STATUS_THREAD_IS_TERMINATING  0xC000004B
#define __SERVER_MAX_DATA 5
typedef unsigned int data_size_t;
struct request_header { int req; data_size_t request_size, reply_size; };
struct reply_header { unsigned int error; data_size_t reply_size; };
union generic_request { struct request_header request_header; int pad[16]; };
union generic_reply { struct reply_header reply_header; int pad[16]; };
struct __server_request_info
{
    union { union generic_request req; union generic_reply reply; } u;
    unsigned int data_count;
    void *reply_data;
    struct { const void *ptr; data_size_t size; } data[__SERVER_MAX_DATA];
};
#define PIPE_BYTES 65536
#define THREADS 8

/* ---- the server ---- */
''' + bells + r'''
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
};
static struct process process1 = { 0x20 };
static struct thread threads[THREADS], *current;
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
static void kill_thread( struct thread *thread, int violent ) { (void)thread; (void)violent; }
static void fatal_protocol_error( struct thread *thread, const char *err, ... )
{
    fprintf( stderr, "protocol error, thread %x: %s\n", thread->id, err );
    exit( 1 );
}
static void call_req_handler( struct thread *thread );
void read_request( struct thread *thread );
void ios_fd_poll_in( struct fd *fd ) { if (fd->events & POLLIN) read_request( fd->thread ); }
''' + server + r'''
/* echo: the reply is every request byte inverted, or as many of them as the client takes */
static void call_req_handler( struct thread *thread )
{
    data_size_t i, size = thread->req.request_header.request_size, max = thread->req.request_header.reply_size;
    union generic_reply reply;

    current = thread;
    memset( &reply, 0, sizeof(reply) );
    current->reply_size = size < max ? size : max;
    current->reply_data = current->reply_size ? malloc( current->reply_size ) : NULL;
    for (i = 0; i < current->reply_size; i++)
        ((unsigned char *)current->reply_data)[i] = ~((unsigned char *)thread->req_data)[i];
    reply.reply_header.error = size;
    reply.reply_header.reply_size = current->reply_size;
    send_reply( &reply );
    current = NULL;
}
''' + service + r'''
static volatile int stop, waiting;
static void *server_loop( void *arg )
{
    (void)arg;
    while (!stop)
    {
        if (!sem_wait_5s() && waiting)
        {
            fprintf( stderr, "STUCK: a transfer waits for a scan of the server loop\n" );
            exit( 1 );
        }
        __atomic_store_n( &ios_srv_wake_pending, 0, __ATOMIC_SEQ_CST );
        ios_doorbell_service();   /* a request left partly unread stays rung; its client rings again */
    }
    return NULL;
}

/* ---- the client ---- */
struct thread_data { int request_fd, reply_fd; };
static __thread struct thread_data tdata;
static struct thread_data *get_thread_data(void) { return &tdata; }
#define IOS_INFLIGHT_SLOTS 64
struct ios_inflight_entry { int request_fd, req; unsigned long long t0_ns; unsigned int tid; } ios_srv_inflight[IOS_INFLIGHT_SLOTS];
#define CLOCK_UPTIME_RAW 0
static unsigned long long clock_gettime_nsec_np( int c ) { (void)c; return 0; }
struct fake_teb { struct { void *UniqueProcess, *UniqueThread; } ClientId; };
static __thread struct fake_teb teb;
static struct fake_teb *NtCurrentTeb(void) { return &teb; }
#define HandleToULong(h) ((unsigned int)(uintptr_t)(h))
static unsigned int GetCurrentThreadId(void) { return HandleToULong( teb.ClientId.UniqueThread ); }
int ios_swap_late_kw_begin( const void *p, size_t n ) { (void)p; (void)n; return 0; }
void ios_swap_late_kw_end( int k ) { (void)k; }
static int fd_socket = -1;
volatile int ios_srv_req_count, g_madeira_srv_direct;
#define IOS_SECTION_ABORT 0x40000000u
static uintptr_t ios_section_state(void) { return 0; }
static BOOL ios_defer_section_abort(void) { return FALSE; }
static void ios_bg_qos_check(void) {}
static BOOL ios_srv_try_direct( struct __server_request_info *req, unsigned int *status ) { (void)req; (void)status; return FALSE; }
static void ios_fdt_autopsy( const char *what, int fd, int ret, int err ) { (void)what; (void)fd; (void)ret; (void)err; }
static volatile int aborted;
static __attribute__((noreturn)) void abort_thread( int status ) { (void)status; aborted++; pthread_exit( NULL ); }
static __attribute__((noreturn)) void server_protocol_perror( const char *err ) { perror( err ); exit( 1 ); }
/* a reply into JIT-pool memory: check-rwx-kernel-writes.py */
#define IOS_REPLY_PAGE 0x1000
static uintptr_t ios_reply_rw_alias( uintptr_t addr ) { (void)addr; return 0; }
static BOOL ios_read_reply_paged( uintptr_t dst, size_t size, BOOL *fault ) { (void)dst; (void)size; (void)fault; exit( 1 ); }

/* counts the writes with data and, with faults on, cuts them short or fails them with EINTR */
static __thread unsigned int writes, faults, seed;
static __thread size_t largest;
static ssize_t test_writev( int fd, const struct iovec *vec, int count )
{
    struct iovec part[__SERVER_MAX_DATA + 1];
    size_t total = 0, left;
    int i;

    for (i = 0; i < count; i++) total += vec[i].iov_len;
    writes++;
    if (total > largest) largest = total;
    if (!faults) return writev( fd, vec, count );
    seed = seed * 1103515245 + 12345;
    if (!((seed >> 16) % 3)) { errno = EINTR; return -1; }
    /* the header always goes whole: the pipe is empty then */
    left = 64 + (seed >> 8) % 30000;
    for (i = 0; i < count && left; i++)
    {
        part[i] = vec[i];
        if (part[i].iov_len > left) part[i].iov_len = left;
        left -= part[i].iov_len;
    }
    return writev( fd, part, i );
}
#define writev test_writev
''' + client + r'''
#undef writev

static void attach( int k )
{
    static char block[PIPE_BYTES];
    int request[2], reply[2], i, n;
    struct thread *t = &threads[k];

    if (pipe( request ) || pipe( reply )) { perror( "pipe" ); exit( 1 ); }
    /* Darwin grows a pipe's buffer on demand while the system's pipe memory lasts; a grown buffer stays */
    for (i = 0; i < 2; i++)
    {
        int *p = i ? reply : request;
        fcntl( p[1], F_SETFL, O_NONBLOCK );
        n = write( p[1], block, PIPE_BYTES );
        if (n != PIPE_BYTES) { printf( "SKIP: this host's pipes hold %d bytes now\n", n ); exit( 0 ); }
        while (n) n -= read( p[0], block, n );
        fcntl( p[1], F_SETFL, 0 );
    }
    fcntl( request[0], F_SETFL, O_NONBLOCK );
    fcntl( reply[1], F_SETFL, O_NONBLOCK );
    t->process = &process1;
    t->request.unix_fd = request[0]; t->request.events = POLLIN; t->request.thread = t; t->request_fd = &t->request;
    t->reply.unix_fd = reply[1]; t->reply.thread = t; t->reply_fd = &t->reply;
    tdata.request_fd = request[1];
    tdata.reply_fd = reply[0];
    teb.ClientId.UniqueThread = (void *)(uintptr_t)(0x24 + 4 * k * 37);
    __atomic_store_n( &t->id, 0x24 + 4 * k * 37, __ATOMIC_SEQ_CST );
}

static void call( const unsigned char *data, unsigned char *out, data_size_t size, data_size_t reply_max, int parts )
{
    struct __server_request_info req;
    data_size_t done = 0, got = size < reply_max ? size : reply_max, i;
    unsigned int status;

    memset( &req, 0, sizeof(req) );
    req.u.req.request_header.request_size = size;
    req.u.req.request_header.reply_size = reply_max;
    req.reply_data = out;
    for (i = 0; i < (data_size_t)parts; i++)   /* uneven parts, the last takes the rest */
    {
        data_size_t n = i + 1 == (data_size_t)parts ? size - done : (size - done) / (i + 2);
        req.data[i].ptr = data + done;
        req.data[i].size = n;
        done += n;
    }
    req.data_count = size ? parts : 0;
    memset( out, 0x5a, got + 1 );
    writes = 0; largest = 0;
    status = server_call_unlocked( &req );
    if (status != size) { fprintf( stderr, "size %u: the server saw %u bytes\n", size, status ); exit( 1 ); }
    for (i = 0; i < got && out[i] == (unsigned char)~data[i]; i++) ;
    if (i < got || out[got] != 0x5a) { fprintf( stderr, "size %u: reply byte %u differs\n", size, i ); exit( 1 ); }
    if (faults || !size) return;
    if (size + 64 <= PIPE_BYTES && writes != 1)
    { fprintf( stderr, "size %u fits the pipe but took %u writes\n", size, writes ); exit( 1 ); }
    if (largest > PIPE_BYTES)
    { fprintf( stderr, "size %u: one write of %zu bytes cannot fit the pipe\n", size, largest ); exit( 1 ); }
}

static const data_size_t sizes[] = { 0, 1, 63, 64, 4096, 16319, 16320, 16321, 16383, 16384, 16385, 65407, 65408, 65409,
    65471, 65472, 65473, 65535, 65536, 65537, 131007, 131008, 131009, 131072, 196545, 1048575, 1048576, 1048577 };
#define NSIZES (sizeof(sizes) / sizeof(sizes[0]))
static long calls;
static void *client_thread( void *arg )
{
    int k = (int)(long)arg, parts;
    unsigned char *data = malloc( 2 << 20 ), *out = malloc( 2 << 20 );
    unsigned int i, x = k + 1;

    for (i = 0; i < 2 << 20; i++) { x = x * 1103515245 + 12345; data[i] = x >> 16; }
    attach( k );
    seed = k;
    for (faults = 0; faults < 2; faults++)
        for (parts = 1; parts <= __SERVER_MAX_DATA; parts++)
            for (i = 0; i < NSIZES; i++)
            {
                call( data + parts, out, sizes[i], 2 << 20, parts );   /* as large back */
                call( data + k, out, sizes[i], 16, parts );            /* only the request is large */
                __sync_fetch_and_add( &calls, 2 );
            }
    return NULL;
}

/* the server closes the pipe while the client is blocked in the middle of a request */
static void *killed_thread( void *arg )
{
    struct __server_request_info req;
    (void)arg;
    tdata = *(struct thread_data *)arg;
    memset( &req, 0, sizeof(req) );
    req.u.req.request_header.request_size = 1 << 20;
    req.data[0].ptr = calloc( 1, 1 << 20 );
    req.data[0].size = 1 << 20;
    req.data_count = 1;
    server_call_unlocked( &req );
    fprintf( stderr, "a request into a closed pipe returned\n" );
    exit( 1 );
}

int main(void)
{
    pthread_t loop, t[THREADS];
    struct thread_data dead;
    int request[2], reply[2], n;
    char buf[1000];
    long k;

    signal( SIGPIPE, SIG_IGN );
    ios_srv_wake_coalesce = 1;
    waiting = 1;
    pthread_create( &loop, NULL, server_loop, NULL );
    for (k = 0; k < THREADS; k++) pthread_create( &t[k], NULL, client_thread, (void *)k );
    for (k = 0; k < THREADS; k++) pthread_join( t[k], NULL );
    waiting = 0;

    if (pipe( request ) || pipe( reply )) return 1;
    dead.request_fd = request[1];
    dead.reply_fd = reply[0];
    pthread_create( &t[0], NULL, killed_thread, &dead );
    n = read( request[0], buf, sizeof(buf) );   /* it is writing */
    close( request[0] );
    close( reply[1] );
    pthread_join( t[0], NULL );
    if (n <= 0 || aborted != 1) { fprintf( stderr, "killed: read %d, exits %d\n", n, aborted ); return 1; }

    stop = 1;
    semaphore_signal( 1 );
    pthread_join( loop, NULL );
    printf( "%ld requests up to 1 MB each way, byte-equal, no scan needed; a closed pipe ends the thread\n", calls );
    return 0;
}
'''

with tempfile.TemporaryDirectory() as tmp:
    c = Path(tmp) / 'large.c'
    exe = Path(tmp) / 'large'
    c.write_text(harness)
    subprocess.run([os.environ.get('CC', 'cc'), '-O2', '-g', '-pthread', '-std=gnu11', '-Wall', '-Wno-unused-function',
                    '-Wno-sign-compare', '-fsanitize=address,undefined', '-fno-sanitize-recover=undefined',
                    '-I', str(root / 'build'), str(c), '-o', str(exe)], check=True)
    env = dict(os.environ, ASAN_OPTIONS='detect_leaks=0')
    out = subprocess.run([str(exe)], capture_output=True, text=True, timeout=300, env=env)
    if out.returncode:
        raise SystemExit('FAIL: ' + (out.stderr.strip()[-2000:] or f'exit {out.returncode}'))
    print(out.stdout.strip() if out.stdout.startswith('SKIP') else 'PASS: ' + out.stdout.strip())
