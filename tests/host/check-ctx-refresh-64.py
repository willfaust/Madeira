#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_CTX_REFRESH_64: a 64-bit thread's registers are read again at every stop.

Runs stop_thread and ios_wow_ctx_refresh, cut out of wine/server/thread.c, over a stand-in register
read: four stops of a thread that moves in between, then a SetThreadContext kept until the resume.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'wine/server/thread.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
prog = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define WINE_IOS 1
#define STATUS_PENDING 0x103
#define STATUS_SUCCESS 0
#define CTX_NATIVE 0
#define CTX_WOW 1
struct context_data { int machine, pc; };
struct context { void *sync; int status, ios_snapshot, ios_dirty, ios_set; struct context_data regs[2]; };
struct process { int wow; };
struct thread { struct process *process; struct context *context; int ios_start_pending, id; };
static struct thread *current; static int native_machine = 1, debug_level, now;
static int ctx_refresh = -1;
#define is_process_init_done(p) 1
#define ios_process_is_wow64(p) ((p)->wow)
#define signal_sync(s) (void)0
int ios_fill_thread_context( struct thread *t, struct context_data *n, struct context_data *w ) { n->pc = now; return 1; }
static struct context *create_thread_context( struct thread *t ) { struct context *c = calloc( 1, sizeof(*c) ); c->status = STATUS_PENDING; return c; }
''' + ''.join(function(h) for h in ('static int ios_ctx_switch( int *cache', 'int ios_srv_create_suspended_on(void)', 'static int ios_ctx_refresh_64_on(void)',
        'static void ios_wow_ctx_refresh( struct thread *thread )', 'void stop_thread( struct thread *thread )')) + r'''
int main( int argc, char **argv )
{
    struct process p = { atoi( argv[1] ) }; struct thread t = { &p }; int i, stale = 0;
    for (i = 1; i <= 4; i++) { now = i; stop_thread( &t ); stale += t.context->regs[CTX_NATIVE].pc != i; }
    if (argc > 2)
    {
        t.context->regs[CTX_NATIVE].pc = 100; t.context->ios_set = 1; now = 5; stop_thread( &t );
        if (t.context->regs[CTX_NATIVE].pc != 100) return 50;      /* Set then Get gives what was set */
        t.context->ios_set = 0; stop_thread( &t );                 /* resume_thread() clears it */
        if (t.context->regs[CTX_NATIVE].pc != 5) return 51;
    }
    return stale;
}
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    run = lambda env, *a: subprocess.run([f'{t}/t', *a], env={**os.environ, **env}, stderr=subprocess.DEVNULL).returncode
    on = {'MADEIRA_CTX_REFRESH_64': '1'}
    ok(run({}, '0') == 3, 'off (default): 3 of 4 answers for a 64-bit thread are old, as before')
    ok(run(on, '0') == 0, 'on: 4 of 4 are current')
    ok(run(on, '0', 'set') == 0, 'on: a SetThreadContext is kept until the resume')
    ok(run({}, '1') == 0 and run(on, '1') == 0, '32-bit threads are read again either way')
ok('if (thread->context) thread->context->ios_set = 0;' in function('int resume_thread( struct thread *thread )'), 'the resume clears the mark')
sys.exit(bool(bad))
