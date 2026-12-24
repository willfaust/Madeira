#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_CREATE_SUSPENDED: a program started with CREATE_SUSPENDED waits for its ResumeThread.

Runs the start decision of server_init_process_done (build/ntdll-unix/server_ios.c) and stop_thread
(wine/server/thread.c), cut out of the source: off (default) the wait is dropped, as before; on it is
kept, and reading the registers of the waiting first thread, 32-bit or 64-bit, leaves its context
pending for the thread to post (a captured one makes the thread's own wait fail).
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
read = lambda p: (root / p).read_text().replace('\r\n', '\n')
thr, srv, prc = read('wine/server/thread.c'), read('build/ntdll-unix/server_ios.c'), read('wine/server/process.c')
def function(s, head):
    a = s.index(head); return s[a:s.index('\n}\n', a) + 3]
a = srv.index('    if (suspend && ios_create_suspended_on())')
start = srv[a:srv.index('\n    }\n', a) + 7]
prog = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define WINE_IOS 1
#define STATUS_PENDING 0x103
#define STATUS_SUCCESS 0
#define CTX_NATIVE 0
#define CTX_WOW 1
#define dprintf(...) (void)0
#define STDERR_FILENO 2
struct context_data { int machine, pc; };
struct context { void *sync; int status, ios_snapshot, ios_dirty, ios_set; struct context_data regs[2]; };
struct process { int wow; };
struct thread { struct process *process; struct context *context; int ios_start_pending, id; };
static struct thread *current; static int native_machine = 1, debug_level, ctx_refresh = -1;
#define is_process_init_done(p) 1
#define ios_process_is_wow64(p) ((p)->wow)
#define signal_sync(s) (void)0
int ios_fill_thread_context( struct thread *t, struct context_data *n, struct context_data *w ) { return 1; }
static struct context *create_thread_context( struct thread *t ) { struct context *c = calloc( 1, sizeof(*c) ); c->status = STATUS_PENDING; return c; }
''' + function(srv, 'static int ios_create_suspended_on(void)') + ''.join(function(thr, h) for h in (
        'static int ios_ctx_switch( int *cache', 'static int ios_ctx_refresh_64_on(void)', 'int ios_srv_create_suspended_on(void)',
        'static void ios_wow_ctx_refresh( struct thread *thread )', 'void stop_thread( struct thread *thread )')) + r'''
static int decide( int suspend )
{
''' + start + r'''
    return suspend;
}
int main( int argc, char **argv )
{
    struct process p = { atoi( argv[1] ) }; struct thread t = { &p }, r = { &p };
    current = &r; t.ios_start_pending = 1;
    stop_thread( &t );
    printf( "%d %d %s", decide( 1 ), decide( 0 ), t.context->status == STATUS_PENDING ? "pending" : "captured" );
    return 0;
}
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_CREATE_SUSPENDED'}
    run = lambda e, w: subprocess.run([f'{t}/t', w], env={**env, **e}, capture_output=True, text=True).stdout
    on = {'MADEIRA_CREATE_SUSPENDED': '1'}
    ok(run({}, '0') == '0 0 captured' and run({}, '1') == '0 0 pending', 'off (default): the program runs at once, as before')
    ok(run(on, '0') == '1 0 pending', 'on: a 64-bit program waits, and its registers come from the thread itself')
    ok(run(on, '1') == '1 0 pending', 'on: a 32-bit program too')
ok('if (current->ios_start_pending && !(reply->suspend && ios_srv_create_suspended_on()))' in prc, 'the server keeps the start wait of a thread that parks')
sys.exit(bool(bad))
