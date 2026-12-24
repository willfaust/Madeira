#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_SUBFLOOR_EXCL: LDXR/STXR pairs on a serviced low address are atomic.

Runs ios_subfloor_exclusive, ios_emulate_load and ios_emulate_store_rel, cut out of
build/ntdll-unix/signal_arm64_ios.c, on LDAXR w0,[x1] / STLXR w2,w0,[x1] from four threads that each
add 1 to the same word 50,000 times, as ios_subfloor_service calls them.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/signal_arm64_ios.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
prog = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef struct { uint64_t x[31], sp; } ucontext_t;
#define REGn_sig(n, c) ((c)->x[n])
#define SP_sig(c) ((c)->sp)
static uint64_t ios_get_reg( ucontext_t *c, int r ) { return r == 31 ? 0 : c->x[r]; }
''' + function('static int ios_subfloor_exclusive( ucontext_t *ctx, uint32_t insn, uintptr_t real )\n{') + r'''
#define LDAXR 0x885FFC20u   /* ldaxr w0, [x1] */
#define STLXR 0x8802FC20u   /* stlxr w2, w0, [x1] */
static uint32_t word;
static void one( ucontext_t *c, uint32_t insn )
{
    if (ios_subfloor_exclusive( c, insn, (uintptr_t)&word )) return;
    if (insn == LDAXR) c->x[0] = *(volatile uint32_t *)&word;             /* ios_emulate_load */
    else { *(volatile uint32_t *)&word = c->x[0]; c->x[2] = 0; }          /* ios_emulate_store_rel */
}
static void *worker( void *arg )
{
    ucontext_t c = {{0}}; int i;
    c.sp = (uint64_t)(uintptr_t)&c;
    for (i = 0; i < 50000; i++) do { one( &c, LDAXR ); c.x[0] = (uint32_t)(c.x[0] + 1); one( &c, STLXR ); } while (c.x[2]);
    return NULL;
}
int main( void )
{
    pthread_t t[4]; int i; ucontext_t c = {{0}};
    c.sp = 16; one( &c, STLXR );
    if (getenv( "MADEIRA_SUBFLOOR_EXCL" ) == NULL && (c.x[2] != 1 || word)) return 2;   /* no load before it: fails, writes nothing */
    word = 0;
    for (i = 0; i < 4; i++) pthread_create( &t[i], NULL, worker, NULL );
    for (i = 0; i < 4; i++) pthread_join( t[i], NULL );
    printf( "%u", word );
    return 0;
}
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-O1', '-pthread', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_SUBFLOOR_EXCL'}
    on = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True)
    off = subprocess.run([f'{t}/t'], env={**env, 'MADEIRA_SUBFLOOR_EXCL': '0'}, capture_output=True, text=True)
    ok(on.returncode == 0 and on.stdout == '200000', f'on: 4 threads x 50000 = {on.stdout}')
    print(f'NOTE: off: the old way counts {off.stdout} of 200000')
s = function('static int ios_subfloor_service( ucontext_t *ctx, void *fault_addr, const char *via, void *peb )\n{')
ok(s.index('ios_subfloor_backing_probe(') < s.index('ios_subfloor_exclusive( ctx, insn, real )') < s.index('ios_emulate_load( ctx, insn, real )'),
   'the service tries it after the backing check and before the plain emulators')
sys.exit(bool(bad))
