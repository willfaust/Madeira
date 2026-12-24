#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_KEYED_EVENT_HOLD: a thread that ends while its program gets its default keyed event frees the lock first."""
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

s = read('build/ntdll-unix/loader_ios.c')
code = r"""
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef void *HANDLE; typedef unsigned long ULONG_PTR; typedef int NTSTATUS;
typedef struct { void *Peb; struct { HANDLE UniqueProcess; } ClientId; } TEB;
#define ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))
#define GENERIC_READ 1
#define GENERIC_WRITE 2
#define ERR(...) ((void)0)
static __thread TEB *cur; static __thread int killed, depth, aborted;
static TEB *NtCurrentTeb(void) { return cur; }
static HANDLE keyed_event = (HANDLE)0x44;
int ios_slot_reuse_on(void) { return 1; }
int ios_peb_is_dead( const void *p ) { return 0; }
/* the server side: as in server_ios.c, a thread of an ended program exits at its next request, or on leaving the section */
static void server_enter_uninterrupted_section( pthread_mutex_t *m, sigset_t *s ) { pthread_mutex_lock( m ); depth++; }
static void server_leave_uninterrupted_section( pthread_mutex_t *m, sigset_t *s ) { depth--; pthread_mutex_unlock( m ); if (!depth && aborted) pthread_exit( 0 ); }
static NTSTATUS NtCreateKeyedEvent( HANDLE *h, int a, void *o, int f )
{
    static int n = 0x100;
    if (killed) { if (!depth) pthread_exit( 0 ); aborted = 1; return (NTSTATUS)0xC000004B; }
    *h = (HANDLE)(ULONG_PTR)(n += 4); return 0;
}
""" + re.search(r'^static [^\n]*\n?[^;]*ios_keyed_events\[[^;]*;', s, re.M).group(0) + '\n' + \
 '\n'.join(m for m in re.findall(r'^static [^\n(]*(?:ios_keyed_event_next|ios_keyed_event_lock)[^\n]*;', s, re.M)) + '\n' + \
 func(s, 'static void ios_keyed_event_store( void *peb') + func(s, 'void ios_default_keyed_event_release( void *peb )') + \
 (func(s, 'static int ios_keyed_event_hold(void)') if 'ios_keyed_event_hold' in s else '') + func(s, 'HANDLE ios_default_keyed_event(void)') + r"""
static volatile int done;
static void *a( void *x ) { static TEB t = { (void *)0xA000, { (HANDLE)0x20 } }; cur = &t; killed = 1; ios_default_keyed_event(); return 0; }
static void *b( void *x ) { static TEB t = { (void *)0xB000, { (HANDLE)0x30 } }; cur = &t; if (ios_default_keyed_event() != keyed_event) done = 1; ios_default_keyed_event_release( (void *)0xA000 ); done++; return 0; }
int main(void)
{
    pthread_t p, q; int i;
    pthread_create( &p, 0, a, 0 ); pthread_join( p, 0 ); pthread_create( &q, 0, b, 0 );
    for (i = 0; i < 20 && done < 2; i++) usleep( 50000 );
    puts( done == 2 ? "goes on" : "stuck" ); return 0;
}
"""
run(code, ((None, '', 'goes on', 'unset: another program gets its event after a thread ended inside the first call'),
           ('0', '', 'stuck', '0: it waits for ever, as before')), 'MADEIRA_KEYED_EVENT_HOLD')
sys.exit(bool(bad))
