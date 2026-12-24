#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_ALERT_KILL_WAKE: threads asleep on a lock end when their program is ended.

Runs the killed-process table of wine/dlls/ntdll/unix/sync.c, cut out of the source, with parked
threads of two programs on real condition variables: ending program A ends A's sleepers and leaves
B's alone; a new program at A's PEB address keeps running; with the switch off (default) nothing is
woken. Also checks both calls in NtWaitForAlertByThreadId and the server and registration hooks.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
read = lambda p: (root / p).read_text().replace('\r\n', '\n')
src = read('wine/dlls/ntdll/unix/sync.c')
def function(s, head):
    a = s.index(head); return s[a:s.index('\n}\n', a) + 3]
a = src.index('#define IOS_KILLED_PEB_MAX 64')
block = src[a:src.index('static int ios_alert_waiter_slot( void *tid )', a)]
prog = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef int LONG; typedef void *HANDLE;
#define dprintf(...) 0
#define InterlockedIncrement(p) __sync_add_and_fetch( p, 1 )
#define IOS_ALERT_WAITER_MAX 512
static struct { void *volatile tid; const void *addr; void *peb; } ios_alert_waiters[IOS_ALERT_WAITER_MAX];
static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t c = PTHREAD_COND_INITIALIZER;
static int alerted[8], ended[8];
static __thread int me;
static int NtAlertThreadByThreadId( HANDLE t ) { pthread_mutex_lock( &m ); alerted[(intptr_t)t - 1] = 1; pthread_cond_broadcast( &c ); pthread_mutex_unlock( &m ); return 0; }
static void abort_thread( int st ) { ended[me] = st; pthread_exit( NULL ); }
''' + block + r'''
static char peb_a, peb_b;
static void *sleeper( void *arg )
{
    me = (int)(intptr_t)arg;
    ios_alert_waiters[me].peb = me < 2 ? &peb_a : &peb_b; ios_alert_waiters[me].tid = (void *)(intptr_t)(me + 1); ios_alert_waiters[me].addr = &m;
    ios_alert_exit_if_killed( ios_alert_waiters[me].peb, me );
    pthread_mutex_lock( &m ); while (!alerted[me]) pthread_cond_wait( &c, &m ); alerted[me] = 0; pthread_mutex_unlock( &m );
    ios_alert_exit_if_killed( ios_alert_waiters[me].peb, me );
    ended[me] = -1;   /* woken without being killed: goes on */
    return NULL;
}
int main( void )
{
    pthread_t t[4]; int i;
    for (i = 0; i < 4; i++) pthread_create( &t[i], NULL, sleeper, (void *)(intptr_t)i );
    usleep( 100000 );
    ios_alert_process_killed( &peb_a, 7 );
    usleep( 100000 );
    if (!getenv( "MADEIRA_ALERT_KILL_WAKE" )) return ended[0] || ended[1] || ended[2] || ended[3];
    if (ended[0] != 7 || ended[1] != 7 || ended[2] || ended[3]) return 1;
    if (ios_alert_waiters[0].tid || ios_alert_waiters[0].addr) return 2;
    pthread_create( &t[0], NULL, sleeper, 0 ); pthread_join( t[0], NULL );
    if (ended[0] != 7) return 3;                    /* a thread of the ended program that goes to sleep now */
    ios_alert_process_started( &peb_a ); ended[0] = 0;
    pthread_create( &t[0], NULL, sleeper, 0 ); usleep( 100000 );
    if (ended[0]) return 4;                         /* a new program at the same address sleeps as usual */
    NtAlertThreadByThreadId( (void *)1 ); pthread_join( t[0], NULL );
    return ended[0] == -1 ? 0 : 5;
}
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-pthread', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_ALERT_KILL_WAKE'}
    ok(subprocess.run([f'{t}/t'], env=env).returncode == 0, 'off (default): nobody is woken, as before')
    ok(subprocess.run([f'{t}/t'], env={**env, 'MADEIRA_ALERT_KILL_WAKE': '1'}).returncode == 0, 'on: only the ended program\'s sleepers end; its PEB address can be used again')
w = function(src, 'NTSTATUS WINAPI NtWaitForAlertByThreadId(')
ok(w.count('ios_alert_exit_if_killed( NtCurrentTeb()->Peb, ios_wslot );') == 2, 'the wait checks before it sleeps and after it wakes')
ok('ios_alert_process_killed(' in function(read('wine/server/process.c'), 'static void process_killed( struct process *process )'), 'the server reports the end')
ok('ios_alert_process_started( peb_id );' in function(read('build/ntdll-unix/server_ios.c'), 'static void ios_register_proc_socket(void *peb_id, int fd)'), 'a new program clears its address')
sys.exit(bool(bad))
