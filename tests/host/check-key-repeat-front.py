#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_KEY_REPEAT_STOP: a held key stops repeating when another window gets the front."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

s = read('build/wineserver/queue_ios.c')
code = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef struct { int foreground; } input_shm_t;
typedef struct { struct { input_shm_t input; } shm; } shared_object_t;
struct thread_input { input_shm_t *shared; int user_time; };
struct process { int id; };
struct desktop { struct thread_input *foreground_input; int foreground_pid; struct { int input; int win; void *timeout; } key_repeat; };
#define SET_CURSOR_NOCLIP 0
#define SHARED_WRITE_BEGIN(o, t) do { t *shared = (o);
#define SHARED_WRITE_END } while (0)
static int monotonic_time, removed;
static void set_clip_rectangle( struct desktop *d, void *r, unsigned f, int reset ) {}
static void remove_timeout_user( void *t ) { removed++; }
""" + func(s, 'static void stop_key_repeat( struct desktop *desktop )\n{') + func(s, 'static void set_foreground_input( struct desktop *desktop, struct process *process, struct thread_input *input )\n{') + r"""
int main(void)
{
    input_shm_t a = {0}, b = {0}; struct thread_input ia = { &a }, ib = { &b }; struct process p = { 1 }; struct desktop d = { &ia };
    d.key_repeat.timeout = &d;
    set_foreground_input( &d, &p, &ia ); printf( "%d ", d.key_repeat.timeout != NULL );
    set_foreground_input( &d, &p, &ib ); printf( "%d %d %d\n", d.key_repeat.timeout != NULL, removed, b.foreground ); return 0;
}
"""
run(code, ((None, '', '1 0 1 1', 'unset: the repeat goes on in the same window and ends when another one gets the front'),
           ('0', '', '1 1 0 1', '0: it goes on in the new window, as before')), 'MADEIRA_KEY_REPEAT_STOP')
sys.exit(bool(bad))
