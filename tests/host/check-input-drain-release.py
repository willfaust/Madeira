#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_INPUT_DRAIN_RELEASE: a thread that ends inside the input drain gives the drain back."""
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

s = read('app/Madeira/Winios/Winios.m')
code = r"""
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
typedef int BOOL;
#define TRUE 1
#define FALSE 0
#define MOUSEEVENTF_MOVE 0x0001
#define KEYEVENTF_KEYUP 0x0002
#define WINIOS_RING_SIZE 256
#define WINIOS_EV_MOUSE 0
#define WINIOS_EV_KEY 1
#define WINIOS_EV_TEXT 2
static double CACurrentMediaTime(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static __thread int killed; static int delivered;
/* server_ios.c: a request on the closed pipe of an ended program ends the thread */
static void server_call(void) { if (killed) pthread_exit(0); delivered++; }
static void winios_drv_post_mouse(int x, int y, unsigned f, unsigned d, void *h) { server_call(); }
static void winios_drv_post_key(unsigned short v, unsigned f) { server_call(); }
typedef struct { unsigned int type; int x, y; unsigned int flags, data; } winios_input_event_t;
static int winios_drain_text(const winios_input_event_t *e) { return e->type == WINIOS_EV_TEXT; }
""" + between(s, 'static struct {\n    winios_input_event_t buf', 'int winios_try_post_text(') + \
 (between(s, 'static pthread_key_t g_drain_key;', '/* Serial, nonblocking consumer') if 'g_drain_key;' in s else '') + func(s, 'static BOOL winios_drain_input(void) {') + r"""
static void push(int type, int x) { winios_input_event_t e = { type, x, 0, type == WINIOS_EV_MOUSE ? MOUSEEVENTF_MOVE : 0, 0 };
    g_input_q.buf[g_input_q.head] = e; g_input_q.head = (g_input_q.head + 1) % WINIOS_RING_SIZE; }
static void *old_program(void *a) { killed = 1; winios_drain_input(); return 0; }
static void *new_program(void *a) { int i; for (i = 0; i < 100; i++) { winios_drain_input(); usleep(1000); } return 0; }
int main(void) {
    pthread_t t; int i; freopen("/dev/null", "w", stderr);
    push(WINIOS_EV_MOUSE, 1);
    pthread_create(&t, 0, old_program, 0); pthread_join(t, 0);
    for (i = 0; i < 10; i++) push(WINIOS_EV_KEY, 'A' + i);
    pthread_create(&t, 0, new_program, 0); pthread_join(t, 0);
    printf("%d\n", delivered); return 0;
}
"""
run(code, ((None, '', '10', 'unset: after a program ended inside the drain, the next one gets all 10 keys'),
           ('0', '', '0', '0: it gets none, as before')), 'MADEIRA_INPUT_DRAIN_RELEASE')
sys.exit(bool(bad))
