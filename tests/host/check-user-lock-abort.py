#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_USER_LOCK_ABORT: a thread killed under win32u's user lock releases it before it exits.

user_mutex is one mutex for every program in the app. Runs the section helpers of
build/ntdll-unix/server_ios.c and user_lock / user_unlock of build/win32u-unix/sysparams_ios.c, cut
out of the source, with a stand-in request that finds its pipe closed. A second thread (another
program) then takes the lock: free with the switch on, held for good with it off. A nested lock exits
only at the outermost unlock.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
srv = (root / 'build/ntdll-unix/server_ios.c').read_text().replace('\r\n', '\n')
w32 = (root / 'build/win32u-unix/sysparams_ios.c').read_text().replace('\r\n', '\n')
def function(s, head):
    a = s.index(head); return s[a:s.index('\n}\n', a) + 3]
a = srv.index('#ifdef WINE_IOS\n/* A thread killed inside an uninterrupted section')
helpers = srv[a:srv.index('#endif\n', a) + 7]
prog = r'''
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#define WINE_IOS 1
typedef int BOOL;
#define TRUE 1
#define FALSE 0
static unsigned GetCurrentThreadId(void) { return (unsigned)(uintptr_t)pthread_self(); }
static __thread int unlocks_seen;
static int exited_after = -1;
static void abort_thread( int s ) { exited_after = unlocks_seen; pthread_exit( NULL ); }
static pthread_mutex_t user_mutex; static unsigned user_lock_thread, user_lock_rec;
''' + helpers + function(srv, 'void ios_server_section_enter(void)') + function(srv, 'void ios_server_section_leave(void)') \
    + function(w32, 'static int user_lock_section_on(void)') + function(w32, 'void user_lock(void)') + function(w32, 'void user_unlock(void)') + r'''
static void request(void) { if (!ios_defer_section_abort()) abort_thread( 1 ); }
static int depth;
static void *killed( void *a )
{
    int i;
    for (i = 0; i < depth; i++) user_lock();
    request();
    for (i = 0; i < depth; i++) { unlocks_seen++; user_unlock(); }
    return (void *)1;   /* must not come back */
}
int main( int argc, char **argv )
{
    pthread_t t; void *r = NULL; pthread_mutexattr_t at; int st;
    pthread_mutexattr_init( &at ); pthread_mutexattr_settype( &at, PTHREAD_MUTEX_RECURSIVE ); pthread_mutex_init( &user_mutex, &at );
    depth = atoi( argv[1] );
    pthread_create( &t, NULL, killed, NULL ); pthread_join( t, &r );
    if (r) return 2;
    st = pthread_mutex_trylock( &user_mutex );
    if (!st && (exited_after != depth || user_lock_rec)) return 3;
    return !!st;   /* 1: the next program would hang */
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-pthread', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for env, d, want, what in (('1', '1', 0, 'on: killed under the lock: the lock is free afterwards'),
                               ('1', '3', 0, 'on: nested three deep: exits after the last unlock'),
                               ('0', '1', 1, 'off: the lock stays held, as before')):
        got = subprocess.run([f'{t}/t', d], env={**os.environ, 'MADEIRA_USER_LOCK_ABORT': env}, stderr=subprocess.DEVNULL).returncode
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL ({got}): ') + what)
sys.exit(bool(bad))
