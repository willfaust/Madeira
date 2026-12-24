#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_FAST_EVENT_RELEASE: SetEvent then ResetEvent releases a waiting thread.

Runs madeira_fast_event_op and madeira_fast_wait, cut out of wine/dlls/ntdll/unix/sync.c, with the
real cell header: a thread waits on a manual-reset event, another sets and resets it at once.
With the switch on every wait returns; with it off (default) most run into the 2 ms cap, which is
where the wait goes to the server and sleeps on. A wait on an event nobody sets must still time out.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'wine/dlls/ntdll/unix/sync.c').read_text().replace('\r\n', '\n').replace('__asm__ __volatile__( "isb" ::: "memory" );', '')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
prog = r'''
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>
#include <linux/futex.h>
#define madeira_fast_park host_unused_park
#define madeira_fast_wake host_unused_wake
#include "madeira_fastsync.h"
#undef madeira_fast_park
#undef madeira_fast_wake
static void madeira_fast_park( const int *a, int v, uint64_t ns ) { struct timespec t = { ns / 1000000000, ns % 1000000000 }; syscall( SYS_futex, a, FUTEX_WAIT_PRIVATE, v, &t, NULL, 0 ); }
static void madeira_fast_wake( const int *a, int all ) { syscall( SYS_futex, a, FUTEX_WAKE_PRIVATE, all ? 0x7fffffff : 1, NULL, NULL, 0 ); }
typedef void *HANDLE; typedef int LONG, NTSTATUS; typedef unsigned ACCESS_MASK;
typedef struct { long long QuadPart; } LARGE_INTEGER;
#define STATUS_SUCCESS 0
#define STATUS_TIMEOUT 0x102
#define STATUS_NOT_IMPLEMENTED ((int)0xc0000002)
#define EVENT_MODIFY_STATE 2
#define SYNCHRONIZE 0x100000
#define MADEIRA_FAST_SPIN 1
#define MADEIRA_SPIN_CREDIT_UP 1
#define MADEIRA_SPIN_CREDIT_REARM 1
enum madeira_fast_result { MADEIRA_FAST_MISS, MADEIRA_FAST_DONE, MADEIRA_FAST_SERVER };
static struct madeira_sync_cell the_cell; static int madeira_fast_peek;
static unsigned long long madeira_fast_cap_ns = 2000000;
static int madeira_fastsync_enabled(void) { return 1; }
static int madeira_fast_cells_enabled(void) { return 1; }
static struct madeira_sync_cell *madeira_fast_lookup( HANDLE h, ACCESS_MASK a, unsigned *m, unsigned *g, unsigned *k )
{ *m = 1; *g = 1; *k = MADEIRA_CELL_KIND_EVENT; return &the_cell; }
static unsigned long long madeira_now_ns(void) { struct timespec t; clock_gettime( CLOCK_MONOTONIC, &t ); return t.tv_sec * 1000000000ull + t.tv_nsec; }
static unsigned long long madeira_fast_spin_budget_ns( const LARGE_INTEGER *t, int *p ) { return 0; }
static void madeira_fast_spin_credit_add( int d ) {}
static int madeira_peek_budget(void) { return 1; }
''' + ''.join(function(h) for h in ('static inline int madeira_cell_alive(', 'static inline int madeira_fast_try(',
        'static enum madeira_fast_result madeira_fast_event_op(', 'static inline int madeira_peek_cell(',
        'static int madeira_fast_release_on(void)', 'static NTSTATUS madeira_fast_wait(')) + r'''
static volatile int go, done, released;
static void *waiter( void *a )
{
    int i, n = (int)(intptr_t)a;
    for (i = 0; i < n; i++)
    {
        const LARGE_INTEGER *fb; LARGE_INTEGER st;
        __atomic_store_n( &go, i + 1, __ATOMIC_SEQ_CST );
        if (!madeira_fast_wait( NULL, NULL, &fb, &st )) released++;
        __atomic_store_n( &done, i + 1, __ATOMIC_SEQ_CST );
    }
    return NULL;
}
int main( int argc, char **argv )
{
    int i, n = 300; pthread_t t; const LARGE_INTEGER *fb; LARGE_INTEGER st;
    the_cell.sg = MADEIRA_SG( 1, MADEIRA_CELL_RESET ); the_cell.kind = MADEIRA_CELL_KIND_EVENT;
    madeira_fast_event_op( NULL, 1, NULL ); madeira_fast_event_op( NULL, 0, NULL );   /* a set from before the wait */
    if (madeira_fast_wait( NULL, NULL, &fb, &st ) != STATUS_NOT_IMPLEMENTED) return 9;
    pthread_create( &t, NULL, waiter, (void *)(intptr_t)n );
    for (i = 0; i < n; i++)
    {
        while (__atomic_load_n( &go, __ATOMIC_SEQ_CST ) < i + 1) usleep( 1 );
        while (!__atomic_load_n( &the_cell.waiters, __ATOMIC_SEQ_CST ) && done < i + 1) ;
        madeira_fast_event_op( NULL, 1, NULL ); madeira_fast_event_op( NULL, 0, NULL );
        while (__atomic_load_n( &done, __ATOMIC_SEQ_CST ) < i + 1) usleep( 1 );
    }
    pthread_join( t, NULL );
    printf( "%d", released * 100 / n );
    return 0;
}
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    b = subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-O1', '-pthread', '-I', str(root / 'wine/include/wine'), '-o', f'{t}/t', f'{t}/t.c'], capture_output=True, text=True, timeout=60)
    ok(b.returncode == 0, 'harness compiles' + ('' if not b.returncode else '\n' + b.stderr[-2000:]))
    if b.returncode: sys.exit(1)
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_FAST_EVENT_RELEASE'}
    on = subprocess.run([f'{t}/t'], env={**env, 'MADEIRA_FAST_EVENT_RELEASE': '1'}, capture_output=True, text=True, timeout=60)
    off = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
    ok(on.returncode == 0 and int(on.stdout or 0) >= 99, f'on: {on.stdout}% of the waits are released; an earlier set releases nobody')
    ok(off.returncode == 0, 'off: an earlier set releases nobody')
    print(f'NOTE: off (default): {off.stdout}% are released')
sys.exit(bool(bad))
